import RecorderContracts
import SwiftUI
import WatchCapture
#if canImport(WatchConnectivity)
import WatchConnectivity
#endif

@main
struct WatchRecorderApp: App {
    @StateObject private var model = RecorderModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
        }
    }
}

/// Minimal wiring so the real capture + transfer services are manually
/// exercisable. Drives `stateUpdates()` into the UI, feeds app-lifecycle
/// transitions to the service's honest bookkeeping, and re-pumps the outbox
/// on activation. U1 owns the shipped interface later — this is the
/// exercise-the-real-path shell, not mocks.
@MainActor
final class RecorderModel: ObservableObject {
    @Published private(set) var session: RecordingSession?
    @Published private(set) var finalizedCount = 0
    @Published private(set) var awaitingAckCount = 0
    @Published private(set) var busy = false
    @Published var errorMessage: String?

    let diagnostics: WatchDiagnostics
    let transfer: WatchTransferService
    let capture: WatchCaptureService
    #if canImport(WatchConnectivity)
    private let sessionRelay = SessionSyncRelay()
    #endif

    init() {
        let diagnostics = WatchDiagnostics()
        self.diagnostics = diagnostics
        self.transfer = WatchTransferService(diagnostics: diagnostics)
        self.capture = WatchCaptureService(outbox: transfer, diagnostics: diagnostics)
        diagnostics.emit(.lifecycle, name: "app-init")
        #if canImport(WatchConnectivity)
        let relay = sessionRelay
        Task { [transfer] in
            // Snapshots emitted before WCSession activation (e.g. the
            // recovered state replayed at launch) are re-sent here.
            await transfer.setLinkAvailableHandler { relay.flush() }
            await transfer.activate()
        }
        #else
        Task { [transfer] in
            await transfer.activate()
        }
        #endif
        Task { [capture] in
            await self.refreshStatic()
            for await update in capture.stateUpdates() {
                self.session = update
                // I1 session truth: relay every snapshot to the phone mirror.
                #if canImport(WatchConnectivity)
                sessionRelay.send(update)
                #endif
                await self.refreshCounts()
            }
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            Task { [capture] in await capture.appDidBecomeActive() }
            Task { [transfer] in await transfer.activate() }
            #if canImport(WatchConnectivity)
            sessionRelay.flush()
            #endif
        case .inactive:
            Task { [capture] in await capture.appWillResignActive() }
        case .background:
            Task { [capture] in await capture.appDidEnterBackground() }
        @unknown default:
            break
        }
    }

    func start() { run { try await self.capture.startSession() } }
    func pause() { run { try await self.capture.pauseSession() } }
    func resume() { run { try await self.capture.resumeSession() } }
    func stop() { run { try await self.capture.stopSession() } }

    private func run(_ action: @escaping () async throws -> RecordingSession) {
        guard !busy else { return }
        busy = true
        errorMessage = nil
        Task {
            do {
                let updated = try await action()
                session = updated
                await refreshCounts()
            } catch {
                errorMessage = error.localizedDescription
                diagnostics.emit(.lifecycle, name: "control-failed", severity: .error,
                                 payload: ["error": "\(error)"])
            }
            busy = false
        }
    }

    private func refreshStatic() async {
        session = await capture.currentSession()
        await refreshCounts()
    }

    private func refreshCounts() async {
        guard let id = session?.id else {
            finalizedCount = 0
            awaitingAckCount = 0
            return
        }
        finalizedCount = await capture.finalizedChunks(sessionID: id).count
        awaitingAckCount = await transfer.chunksAwaitingAcknowledgment(sessionID: id).count
    }
}

#if canImport(WatchConnectivity)
/// I1 session-truth relay: forwards each `stateUpdates()` snapshot to the
/// paired phone as `applicationContext` — latest-value semantics match the
/// phone's sessions mirror (`upsertSession`). Shares the `WCSession` that
/// `WatchTransferService` activates; sends are dropped until activation and
/// payloads are `["type": "session", "session": Data(JSON)]`.
final class SessionSyncRelay: @unchecked Sendable {
    private let lock = NSLock()
    private let deliveryQueue = DispatchQueue(label: "com.ziadahmed.WatchRecorder.sessionRelay", qos: .utility)
    /// Latest snapshot, kept so one dropped before activation (or while the
    /// phone was unreachable) is delivered once the link comes up.
    private var latest: RecordingSession?

    func send(_ session: RecordingSession) {
        lock.lock()
        latest = session
        lock.unlock()
        deliverAsync(session)
    }

    /// Re-sends the latest snapshot; called when the phone link comes up.
    func flush() {
        lock.lock()
        let snapshot = latest
        lock.unlock()
        if let snapshot { deliverAsync(snapshot) }
    }

    /// Keep `WCSession` XPC off Watch's main thread so `wcd` stalls never
    /// freeze UI or trigger watchOS watchdogs.
    private func deliverAsync(_ session: RecordingSession) {
        deliveryQueue.async {
            var snapshot = session
            // The watch shows the storage-specific failure. Keep the result of
            // its disk-space check local while relaying the failed recording state.
            if snapshot.failureReason == .lowStorage {
                snapshot.failureReason = .unknown
            }
            guard WCSession.isSupported(),
                  WCSession.default.activationState == .activated,
                  let data = try? JSONEncoder().encode(snapshot)
            else { return }
            let payload: [String: Any] = ["type": "session", "session": data]
            try? WCSession.default.updateApplicationContext(payload)
            // Reachable → also message the phone so it wakes and updates its
            // Live Activity right away (applicationContext can lag).
            if WCSession.default.isReachable {
                WCSession.default.sendMessage(payload, replyHandler: nil, errorHandler: nil)
            }
        }
    }
}
#endif
