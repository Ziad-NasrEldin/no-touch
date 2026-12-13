import SwiftUI
import UIKit
import ActivityKit
import RecorderContracts
import PhoneIntegration
import PhoneStorage

/// Tracks the current recording session (Apple Watch or iPhone) and mirrors it
/// into an in-app banner plus a Live Activity (Lock Screen + Dynamic Island).
///
/// Inputs: session snapshots and chunk arrivals posted by WatchConnectivity
/// or `PhoneCaptureService`, plus a reload from the archive whenever the app
/// becomes active. iOS only lets an app *start* a Live Activity while it is
/// in the foreground, so a start that fails in the background is retried on
/// the next foreground.
@MainActor
final class LiveRecordingStatus: ObservableObject {
    @Published private(set) var session: RecordingSession?
    @Published private(set) var source: RecordingActivityAttributes.ContentState.Source = .watch
    @Published private(set) var clipCount = 0
    @Published private(set) var lastHeardAt: Date?
    /// Whether the session's reported state can still be believed, given how
    /// long its source has been silent. See `MirrorLiveness`.
    @Published private(set) var liveness: MirrorLiveness = .ended

    private weak var coordinator: SessionCoordinator?
    private weak var phoneCapture: PhoneCaptureService?
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var stalenessTask: Task<Void, Never>?
    private nonisolated(unsafe) var livenessTask: Task<Void, Never>?
    private static let keepAliveStalenessTimeout: TimeInterval = 5 * 60
    /// ID of the Live Activity we own (activities are looked up by ID so
    /// the non-Sendable `Activity` never crosses isolation boundaries).
    private var activityID: String?
    private var activitySessionID: String?
    private var isSyncingActivity = false
    private var needsResyncActivity = false

    /// Shown as live (banner + Live Activity). A Watch session that has
    /// gone silent for `SessionLifetimePolicy.mirrorAbandonAfter`, or that
    /// outlived the recording-day ceiling, is not live whatever it last said.
    var isLive: Bool { liveness != .ended }

    /// Reported live, but no word from the source for a while.
    var isStale: Bool { liveness == .stale }

    private func computeLiveness(now: Date = Date()) -> MirrorLiveness {
        guard let session else { return .ended }
        // iPhone-local capture runs in this process; its state is first-hand.
        let evidence = source == .phone ? now : lastHeardAt
        return MirrorLiveness.evaluate(
            state: session.state,
            startedAt: session.startedAt,
            lastEvidenceAt: evidence,
            now: now
        )
    }

    private func refreshLiveness() {
        let now = Date()
        let next = computeLiveness(now: now)
        if next != liveness { liveness = next }
        livenessTask?.cancel()
        livenessTask = nil
        guard let session, source == .watch,
              let delay = MirrorLiveness.secondsUntilNextTransition(
                  state: session.state, startedAt: session.startedAt,
                  lastEvidenceAt: lastHeardAt, now: now
              ) else { return }
        livenessTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay + 1))
            guard !Task.isCancelled, let self else { return }
            await self.syncActivity()
        }
    }

    init(coordinator: SessionCoordinator?, phoneCapture: PhoneCaptureService? = nil) {
        self.coordinator = coordinator
        self.phoneCapture = phoneCapture
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: RecorderLiveNotifications.sessionDidChange, object: nil, queue: .main
        ) { [weak self] note in
            guard let snapshot = note.userInfo?["session"] as? RecordingSession else { return }
            let incomingSource: RecordingActivityAttributes.ContentState.Source =
                (note.userInfo?["source"] as? String) == "phone" ? .phone : .watch
            Task { @MainActor in await self?.apply(snapshot, source: incomingSource) }
        })
        observers.append(center.addObserver(
            forName: RecorderLiveNotifications.chunkDidArrive, object: nil, queue: .main
        ) { [weak self] note in
            let sessionID = note.userInfo?["sessionID"] as? UUID
            Task { @MainActor in await self?.chunkArrived(sessionID: sessionID) }
        })
        // Never query `Activity.activities` synchronously on Thread 0: on a
        // locked-device WatchConnectivity wake (`wcd`), `liveactivitiesd` XPC
        // can block synchronously for >30 s and trip FrontBoard's 0x8BADF00D
        // watchdog kill. Discover existing activities off the main thread first.
        Task { @MainActor [weak self] in
            if let existing = await Self.discoverExistingActivity() {
                self?.activityID = existing.id
                self?.activitySessionID = existing.sessionID
            }
            await self?.reloadFromArchive()
        }
    }

    deinit {
        stalenessTask?.cancel()
        livenessTask?.cancel()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Picks up the active or newest session from the archive (e.g. after
    /// launch or returning to the foreground) and (re)starts the Live Activity.
    func reloadFromArchive() async {
        guard let coordinator else { return }
        let store = coordinator.archiveStore()
        let sessions = (try? await store.sessions()) ?? []
        let phoneSession = await phoneCapture?.currentSession()
        let phoneSessionID = phoneSession?.id

        var candidates = sessions
        if let phoneSession, !candidates.contains(where: { $0.id == phoneSession.id }) {
            candidates.append(phoneSession)
        }
        guard !candidates.isEmpty else { return }

        // Evidence = the newest of: last confirmed capture, newest received
        // clip, and (for the session we already track) the last live signal.
        let now = Date()
        var evidence: [UUID: Date] = [:]
        for candidate in candidates where Self.isSessionLive(candidate.state) {
            var heard = candidate.lastConfirmedCaptureAt ?? candidate.startedAt ?? .distantPast
            if let newestClip = await coordinator.receivedChunks(sessionID: candidate.id)
                .map(\.integrity.wallEndedAt).max() {
                heard = max(heard, newestClip)
            }
            if candidate.id == session?.id, let existing = lastHeardAt {
                heard = max(heard, existing)
            }
            evidence[candidate.id] = heard
        }
        let liveCandidates = candidates.filter { candidate in
            guard Self.isSessionLive(candidate.state) else { return false }
            if candidate.id == phoneSessionID { return true }
            return MirrorLiveness.evaluate(
                state: candidate.state, startedAt: candidate.startedAt,
                lastEvidenceAt: evidence[candidate.id], now: now
            ) != .ended
        }
        let pool = liveCandidates.isEmpty ? candidates : liveCandidates
        guard let chosen = pool.max(by: {
            ($0.startedAt ?? .distantPast) < ($1.startedAt ?? .distantPast)
        }) else { return }

        let resolvedSource: RecordingActivityAttributes.ContentState.Source =
            (chosen.id == phoneSessionID) ? .phone : .watch
        let heardAt = evidence[chosen.id]
            ?? chosen.lastConfirmedCaptureAt ?? chosen.startedAt ?? .distantPast
        await apply(chosen, source: resolvedSource, heardAt: heardAt)
    }

    private func apply(
        _ snapshot: RecordingSession,
        source incomingSource: RecordingActivityAttributes.ContentState.Source,
        heardAt: Date = Date()
    ) async {
        // Do not let a stopped/idle snapshot from one device clobber a
        // different currently-live session on the other device.
        if !Self.isSessionLive(snapshot.state),
           isLive,
           let currentID = session?.id,
           currentID != snapshot.id {
            return
        }
        if session?.id != snapshot.id { clipCount = 0 }
        let previousHeard = session?.id == snapshot.id ? lastHeardAt : nil
        session = snapshot
        source = incomingSource
        lastHeardAt = previousHeard.map { max($0, heardAt) } ?? heardAt
        if let coordinator {
            clipCount = await coordinator.receivedChunks(sessionID: snapshot.id).count
        }
        await syncActivity()
    }

    private func chunkArrived(sessionID: UUID?) async {
        guard let coordinator, let id = sessionID ?? session?.id else {
            await syncActivity()
            return
        }
        let chunks = await coordinator.receivedChunks(sessionID: id)
        // Evidence is when the clip was captured, not when it arrived: a
        // backlog of old clips delivered after reconnecting proves nothing
        // about whether that session is still recording.
        let newestCapture = chunks.map(\.integrity.wallEndedAt).max()
        if session?.id != id {
            let now = Date()
            guard let fresh = try? await coordinator.archiveStore().session(id: id) else { return }
            let phoneID = await phoneCapture?.currentSession()?.id
            let freshLiveness = MirrorLiveness.evaluate(
                state: fresh.state, startedAt: fresh.startedAt,
                lastEvidenceAt: id == phoneID ? now : (newestCapture ?? fresh.lastConfirmedCaptureAt),
                now: now
            )
            // Never let a clip from a dead session displace the one we show.
            if freshLiveness == .ended && isLive { return }
            session = fresh
            source = (id == phoneID) ? .phone : .watch
            lastHeardAt = newestCapture ?? fresh.lastConfirmedCaptureAt
        } else if let newestCapture {
            lastHeardAt = max(lastHeardAt ?? newestCapture, newestCapture)
        }
        clipCount = chunks.count
        await syncActivity()
    }

    private static func isSessionLive(_ state: SessionState) -> Bool {
        state == .recording || state == .paused || state == .interrupted
    }

    // MARK: Live Activity

    private var contentState: RecordingActivityAttributes.ContentState? {
        guard let session else { return nil }
        let phase: RecordingActivityAttributes.ContentState.Phase
        switch (liveness, session.state) {
        case (.ended, _): phase = .stopped
        case (.stale, _): phase = .noSignal
        case (_, .recording): phase = .recording
        case (_, .paused): phase = .paused
        case (_, .interrupted): phase = .interrupted
        default: phase = .stopped
        }
        return .init(
            phase: phase,
            startedAt: session.startedAt ?? Date(),
            clipCount: clipCount,
            lastHeardAt: lastHeardAt ?? Date(),
            source: source
        )
    }

    private func syncActivity() async {
        // Coalesce reentrant syncs across `await` suspension points so
        // concurrent notifications never start duplicate Live Activities or
        // interleave `BackgroundKeepAlive` start/stop calls.
        if isSyncingActivity {
            needsResyncActivity = true
            return
        }
        isSyncingActivity = true
        defer { isSyncingActivity = false }
        repeat {
            needsResyncActivity = false
            await performSyncActivity()
        } while needsResyncActivity
    }

    private func performSyncActivity() async {
        refreshLiveness()
        // BackgroundKeepAlive uses a silent `.playback` audio engine to keep
        // the iPhone awake ONLY while the Apple Watch is actively `.recording`
        // (never `.paused` or `.interrupted`), no iPhone local session is live
        // or activating, and we have heard from the Watch within the staleness window.
        let phoneHasLiveSession = await phoneCapture?.isSessionActiveOrActivating() ?? false
        let remainingFreshness: TimeInterval
        if let heard = lastHeardAt {
            remainingFreshness = Self.keepAliveStalenessTimeout - Date().timeIntervalSince(heard)
        } else {
            remainingFreshness = -1
        }
        let shouldKeepAlive = session?.state == .recording
            && liveness == .live
            && source == .watch
            && !phoneHasLiveSession
            && remainingFreshness > 0

        if shouldKeepAlive {
            BackgroundKeepAlive.shared.start()
            scheduleStalenessTimeout(after: remainingFreshness)
        } else {
            stalenessTask?.cancel()
            stalenessTask = nil
            BackgroundKeepAlive.shared.stop(deactivateSession: !phoneHasLiveSession)
        }
        guard let session, let state = contentState else { return }
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(15 * 60))
        let sessionKey = session.id.uuidString

        // A different recording day replaces any old activity.
        if let id = activityID, activitySessionID != sessionKey {
            await Self.end(id: id, content: nil, after: nil)
            activityID = nil
        }

        if isLive {
            if let id = activityID {
                await Self.update(id: id, content: content)
            } else if UIApplication.shared.applicationState == .active {
                // iOS only permits starting a Live Activity in the foreground,
                // AND `ActivityAuthorizationInfo` / `Activity.request` perform
                // synchronous XPC to `liveactivitiesd` that hangs Thread 0 on
                // locked background wakes (0x8BADF00D). Run off MainActor only
                // while `.active`.
                if let startedID = await Self.requestActivityOffMain(
                    sessionKey: sessionKey,
                    content: content
                ) {
                    activityID = startedID
                    activitySessionID = sessionKey
                }
            }
        } else if let id = activityID {
            await Self.end(id: id, content: content, after: Date().addingTimeInterval(5 * 60))
            activityID = nil
        }
    }

    private func scheduleStalenessTimeout(after delay: TimeInterval) {
        stalenessTask?.cancel()
        let clampedDelay = max(1, delay)
        stalenessTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(clampedDelay))
            guard !Task.isCancelled, let self else { return }
            await self.syncActivity()
        }
    }

    private nonisolated static func discoverExistingActivity() async -> (id: String, sessionID: String)? {
        await Task.detached(priority: .utility) {
            guard let existing = Activity<RecordingActivityAttributes>.activities.first else {
                return nil
            }
            return (existing.id, existing.attributes.sessionID)
        }.value
    }

    private nonisolated static func requestActivityOffMain(
        sessionKey: String,
        content: ActivityContent<RecordingActivityAttributes.ContentState>
    ) async -> String? {
        await Task.detached(priority: .utility) {
            guard ActivityAuthorizationInfo().areActivitiesEnabled else { return nil }
            let started = try? Activity.request(
                attributes: RecordingActivityAttributes(sessionID: sessionKey),
                content: content
            )
            return started?.id
        }.value
    }

    private nonisolated static func update(
        id: String, content: ActivityContent<RecordingActivityAttributes.ContentState>
    ) async {
        await Task.detached(priority: .utility) {
            guard let activity = Activity<RecordingActivityAttributes>.activities.first(where: { $0.id == id }) else { return }
            await activity.update(content)
        }.value
    }

    private nonisolated static func end(
        id: String,
        content: ActivityContent<RecordingActivityAttributes.ContentState>?,
        after date: Date?
    ) async {
        await Task.detached(priority: .utility) {
            guard let activity = Activity<RecordingActivityAttributes>.activities.first(where: { $0.id == id }) else { return }
            await activity.end(content, dismissalPolicy: date.map { .after($0) } ?? .immediate)
        }.value
    }
}

/// In-app banner shown at the top of the Recordings tab while Apple Watch or
/// iPhone is recording (or paused/interrupted).
struct LiveRecordingBanner: View {
    @ObservedObject var status: LiveRecordingStatus

    var body: some View {
        if let session = status.session, status.isLive {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(tint.opacity(0.25))
                        .frame(width: 34, height: 34)
                    Image(systemName: status.isStale
                          ? "antenna.radiowaves.left.and.right.slash"
                          : symbol(session.state)).foregroundStyle(tint)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(status.isStale
                         ? "No signal from \(sourceName)"
                         : "\(title(session.state)) on \(sourceName)")
                        .font(.subheadline.weight(.semibold))
                    Group {
                        if let heard = status.lastHeardAt {
                            if status.isStale {
                                Text("\(status.clipCount) min saved · last heard \(heard, style: .relative) ago")
                            } else {
                                Text("\(status.clipCount) min saved · updated \(heard, style: .relative) ago")
                            }
                        } else {
                            Text("\(status.clipCount) min saved")
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    if status.isStale {
                        Text("Open No Touch on your Watch to check it's still recording.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if session.state == .recording, !status.isStale, let start = session.startedAt {
                    Text(timerInterval: start...Date.distantFuture, countsDown: false)
                        .font(.headline.monospacedDigit())
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 90, alignment: .trailing)
                }
            }
            .padding(12)
            .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 14))
            .accessibilityElement(children: .combine)
        }
    }

    /// "iPad" when this device records locally on an iPad.
    private var sourceName: String {
        status.source == .phone ? DeviceNaming.current : status.source.deviceName
    }

    private var tint: Color {
        if status.isStale { return .orange }
        switch status.session?.state {
        case .recording: return .red
        case .paused: return .orange
        default: return .yellow
        }
    }

    private func title(_ state: SessionState) -> String {
        switch state {
        case .recording: return "Recording"
        case .paused: return "Paused"
        case .interrupted: return "Interrupted"
        default: return "Stopped"
        }
    }

    private func symbol(_ state: SessionState) -> String {
        switch state {
        case .recording: return "mic.fill"
        case .paused: return "pause.fill"
        default: return "exclamationmark.triangle.fill"
        }
    }
}
