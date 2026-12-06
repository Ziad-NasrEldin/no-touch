import Foundation
import Testing
@testable import AudioCapture
@testable import WatchCapture
import PhoneStorage
import RecorderContracts

private func tempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("SessionLifetimeTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

// MARK: - Phone mirror liveness

@Suite struct MirrorLivenessTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func recentEvidenceIsLive() {
        #expect(MirrorLiveness.evaluate(
            state: .recording, startedAt: now - 3600, lastEvidenceAt: now - 60, now: now) == .live)
    }

    @Test func quietSourceIsStale() {
        #expect(MirrorLiveness.evaluate(
            state: .recording, startedAt: now - 3600, lastEvidenceAt: now - 11 * 60, now: now) == .stale)
    }

    /// The reported bug: last heard ~69 h ago, still shown as "Recording".
    @Test func seventyHourOldRecordingIsEnded() {
        let started = now - 69.6 * 3600
        let heard = started + 20 * 60
        #expect(MirrorLiveness.evaluate(
            state: .recording, startedAt: started, lastEvidenceAt: heard, now: now) == .ended)
    }

    @Test func sessionPastDayCeilingIsEndedEvenWithFreshEvidence() {
        #expect(MirrorLiveness.evaluate(
            state: .recording, startedAt: now - 25 * 3600, lastEvidenceAt: now, now: now) == .ended)
    }

    @Test func pausedAndInterruptedAgeOutToo() {
        for state in [SessionState.paused, .interrupted] {
            #expect(MirrorLiveness.evaluate(
                state: state, startedAt: now - 13 * 3600, lastEvidenceAt: now - 12.5 * 3600, now: now) == .ended)
        }
    }

    @Test func stoppedIsNeverLive() {
        #expect(MirrorLiveness.evaluate(
            state: .stopped, startedAt: now - 60, lastEvidenceAt: now, now: now) == .ended)
    }

    @Test func nextTransitionIsTheStaleThreshold() throws {
        let delay = try #require(MirrorLiveness.secondsUntilNextTransition(
            state: .recording, startedAt: now - 3600, lastEvidenceAt: now - 60, now: now))
        #expect(abs(delay - (SessionLifetimePolicy.mirrorStaleAfter - 60)) < 0.001)
        #expect(MirrorLiveness.secondsUntilNextTransition(
            state: .stopped, startedAt: now, lastEvidenceAt: now, now: now) == nil)
    }
}

// MARK: - Snapshot ordering

@Suite struct SnapshotOrderingTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func lateRecordingCannotReviveStopped() {
        let id = UUID()
        let stopped = RecordingSession(id: id, state: .stopped, startedAt: t0, stoppedAt: t0 + 600,
                                       lastConfirmedCaptureAt: t0 + 600)
        let late = RecordingSession(id: id, state: .recording, startedAt: t0,
                                    lastConfirmedCaptureAt: t0 + 600)
        #expect(!SessionSnapshotOrdering.shouldReplace(existing: stopped, with: late))
    }

    @Test func olderEvidenceIsRejectedNewerAccepted() {
        let id = UUID()
        let paused = RecordingSession(id: id, state: .paused, startedAt: t0, lastConfirmedCaptureAt: t0 + 300)
        let olderRecording = RecordingSession(id: id, state: .recording, startedAt: t0, lastConfirmedCaptureAt: t0 + 200)
        let resumed = RecordingSession(id: id, state: .recording, startedAt: t0, lastConfirmedCaptureAt: t0 + 400)
        #expect(!SessionSnapshotOrdering.shouldReplace(existing: paused, with: olderRecording))
        #expect(SessionSnapshotOrdering.shouldReplace(existing: paused, with: resumed))
        let stop = RecordingSession(id: id, state: .stopped, startedAt: t0, stoppedAt: t0 + 500,
                                    lastConfirmedCaptureAt: t0 + 500)
        #expect(SessionSnapshotOrdering.shouldReplace(existing: resumed, with: stop))
    }

    /// End-to-end through the real SQLite store: deliver stop, then a late
    /// "recording" snapshot (the out-of-order WatchConnectivity case).
    @Test func storeKeepsStoppedAfterOutOfOrderDelivery() async throws {
        let store = SQLiteArchiveStore(directory: try tempDir())
        let id = UUID()
        let recording = RecordingSession(id: id, state: .recording, startedAt: t0, lastConfirmedCaptureAt: t0 + 590)
        let stopped = RecordingSession(id: id, state: .stopped, startedAt: t0, stoppedAt: t0 + 600,
                                       lastConfirmedCaptureAt: t0 + 600)
        try await store.upsertSession(recording)
        try await store.upsertSession(stopped)
        try await store.upsertSession(recording)
        let stored = try #require(try await store.session(id: id))
        #expect(stored.state == .stopped)
        #expect(stored.stoppedAt == t0 + 600)
    }
}

// MARK: - Capture relaunch recovery

@Suite struct RelaunchRecoveryTests {
    /// Persistence is ISO-8601 (whole seconds), so test clocks are too.
    private var nowSec: Date { Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)) }

    private func seed(_ session: RecordingSession, in dir: URL) throws {
        let store = CaptureSessionStore(paths: try CapturePaths.makeCustom(root: dir))
        try store.save(PersistedCapture(session: session, nextSequence: 20))
    }

    private func recovered(from dir: URL) async -> RecordingSession? {
        let service = ChunkedCaptureService(directory: dir)
        return await service.currentSession()
    }

    /// Process died 20 min into a session, relaunched ~70 h later: the
    /// session must be closed out at its last confirmed capture, not left
    /// interrupted (or recording) indefinitely.
    @Test func longDeadSessionIsStoppedAtLastEvidence() async throws {
        let dir = try tempDir()
        let started = nowSec - 70 * 3600
        let lastConfirmed = started + 20 * 60
        try seed(RecordingSession(state: .recording, startedAt: started, lastConfirmedCaptureAt: lastConfirmed), in: dir)

        let s = try #require(await recovered(from: dir))
        #expect(s.state == .stopped)
        #expect(s.stoppedAt == lastConfirmed)
        #expect(s.interruptionIntervals.allSatisfy { $0.endedAt != nil })

        // Persisted, so a second relaunch agrees.
        let again = try #require(await recovered(from: dir))
        #expect(again.state == .stopped)
    }

    @Test func recentlyDeadSessionStaysInterruptedForResume() async throws {
        let dir = try tempDir()
        let started = nowSec - 3600
        try seed(RecordingSession(state: .recording, startedAt: started, lastConfirmedCaptureAt: nowSec - 120), in: dir)

        let s = try #require(await recovered(from: dir))
        #expect(s.state == .interrupted)
        #expect(s.failureReason == .unrecoverableTermination)
        #expect(s.interruptionIntervals.last?.endedAt != nil)
    }

    @Test func pausedSessionPastDayCeilingIsStopped() async throws {
        let dir = try tempDir()
        let started = nowSec - 30 * 3600
        try seed(RecordingSession(state: .paused, startedAt: started, lastConfirmedCaptureAt: started + 3600), in: dir)

        let s = try #require(await recovered(from: dir))
        #expect(s.state == .stopped)
        #expect(s.stoppedAt == started + 3600)
    }

    @Test func pausedSessionWithinDayIsUntouched() async throws {
        let dir = try tempDir()
        let started = nowSec - 2 * 3600
        try seed(RecordingSession(state: .paused, startedAt: started, lastConfirmedCaptureAt: started + 3600), in: dir)

        let s = try #require(await recovered(from: dir))
        #expect(s.state == .paused)
    }

    @Test func stoppedSessionIsUntouched() async throws {
        let dir = try tempDir()
        let started = nowSec - 80 * 3600
        let original = RecordingSession(state: .stopped, startedAt: started, stoppedAt: started + 600,
                                        lastConfirmedCaptureAt: started + 600)
        try seed(original, in: dir)
        let s = try #require(await recovered(from: dir))
        #expect(s.state == .stopped)
        #expect(s.stoppedAt == started + 600)
    }
}

// MARK: - Crash-audit regression tests

@Suite struct CrashAuditRegressionTests {
    @Test func concurrentDiagnosticsEmitIsThreadSafe() async throws {
        let dir = try tempDir()
        let diagnostics = CaptureDiagnostics(directory: dir)
        await withTaskGroup(of: Void.self) { group in
            for worker in 0..<8 {
                group.addTask {
                    for i in 0..<40 {
                        diagnostics.emit(
                            .capture,
                            name: "concurrent-tick",
                            payload: ["worker": "\(worker)", "i": "\(i)"]
                        )
                    }
                }
            }
        }
        let events = diagnostics.allEvents()
        #expect(events.count == 320)
    }

    @Test func watchTransferSkipsAlreadyOutstandingOSFileTransfers() async throws {
        final class FakeTransport: WatchChunkTransport, @unchecked Sendable {
            private let lock = NSLock()
            var outstanding: Set<UUID> = []
            var sentChunkIDs: [UUID] = []

            var events: AsyncStream<TransportEvent> {
                AsyncStream { $0.finish() }
            }

            func activate() async throws {}

            func send(fileAt url: URL, chunk: AudioChunkMetadata) async throws {
                lock.withLock {
                    sentChunkIDs.append(chunk.id)
                }
            }

            func outstandingChunkIDs() -> Set<UUID> {
                lock.withLock { outstanding }
            }
        }

        let dir = try tempDir()
        let paths = try CapturePaths.makeCustom(root: dir)
        let sessionID = UUID()
        let chunkID = UUID()
        let chunk = AudioChunkMetadata(
            id: chunkID,
            sessionID: sessionID,
            fileName: "chunk-000000.m4a",
            format: AudioChunkFormat(container: "m4a", codec: "aac", sampleRate: 16_000, channelCount: 1),
            integrity: ChunkIntegrity(
                sha256Hex: "abc",
                byteCount: 4,
                duration: 60,
                sequenceNumber: 0,
                monotonicStartSeconds: 0,
                monotonicEndSeconds: 60,
                wallStartedAt: Date(),
                wallEndedAt: Date()
            )
        )
        let chunkDir = paths.chunksDirectory(sessionID: sessionID)
        try FileManager.default.createDirectory(at: chunkDir, withIntermediateDirectories: true)
        try Data([1, 2, 3, 4]).write(to: paths.url(for: chunk))

        let transport = FakeTransport()
        transport.outstanding = [chunkID]
        let service = WatchTransferService(directory: dir, transport: transport)
        try await service.enqueueForTransfer(chunk)

        #expect(transport.sentChunkIDs.isEmpty)
    }
}
