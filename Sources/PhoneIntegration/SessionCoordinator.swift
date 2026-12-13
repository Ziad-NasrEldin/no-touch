import Foundation
import os
import RecorderContracts
import PhoneAI
import PhoneStorage
#if canImport(Darwin)
import Darwin
#endif
#if os(iOS) && canImport(UIKit)
import UIKit
#endif

/// Phase 2 integration seam (I1): owns the phone-side pipeline end-to-end —
/// receive → durable archive → transcription jobs → cross-chunk regrouping →
/// intelligence jobs → generated metadata — plus deletion propagation and
/// the session-truth mirror. The app binds this type and
/// `ExtendedArchiveStoreProtocol`; everything behind it is lane logic.
///
/// Pipeline order inside `processAnalysisQueue` is deliberate and
/// deterministic: transcription drains first (speech engine), then affected
/// sessions regroup (heuristic + bounded model boundary review), then
/// intelligence drains (text engine). Speech and text inference never run
/// concurrently — `ModelExecutionGate` additionally serializes them to cap
/// peak memory on the 6 GB target device.
public actor SessionCoordinator {
    /// Per-pass counts — surfaced to the app shell and diagnostics so the
    /// pipeline's real progress is observable without test scaffolding.
    public struct DrainSummary: Sendable, Equatable {
        public var transcriptionJobs = 0
        public var intelligenceJobs = 0
        public var regroupedSessions = 0
        public var enqueuedIntelligence = 0
        public init() {}
    }

    private let receiveService: PhoneReceiveService
    private let store: SQLiteArchiveStore
    private let transcriber: SpeechTranscriptionAdapter
    private let intelligence: TextIntelligenceAdapter
    private let runner: AnalysisJobRunner
    private var drainScheduled = false
    private var drainAgain = false
    private var drainInFlight = false
    private var activeAutomaticDrainTask: Task<Void, Never>?
    private var drainWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    /// Gate for opportunistic drains (chunk-arrival kicks, foreground
    /// activation). The app returns false while it is in the background so
    /// GPU/ANE-heavy inference never starts during a short WatchConnectivity
    /// wake — that work belongs to the BGProcessingTask, which calls
    /// `processAnalysisQueue` directly.
    private var canDrainNow: @Sendable () async -> Bool
    /// Called when work is queued but this process can't run it now.
    private var onDeferredWork: @Sendable () -> Void
    /// The text model (MLX) runs on the GPU, which iOS only allows in the
    /// foreground. Defaults to false until explicitly configured so Metal
    /// inference can never fire during a background startup race.
    private var allowsTextModel: @Sendable () async -> Bool
    private let textModelPolicyRelay: AsyncBoolPolicyRelay?

    private var speechModelMayBeLoaded = false
    private var textModelMayBeLoaded = false
    private var speechIdleUnloadTask: Task<Void, Never>?
    private static let speechIdleUnloadDelay: Duration = .seconds(90)
    private static let fairThermalCooldown: Duration = .milliseconds(1_500)

    /// Jobs that failed fewer times than this are retried automatically.
    public static let maxAutomaticAttempts = 3

    public func setDrainPolicy(
        canDrainNow: @escaping @Sendable () async -> Bool,
        onDeferredWork: @escaping @Sendable () -> Void,
        allowsTextModel: @escaping @Sendable () async -> Bool = { false }
    ) {
        self.canDrainNow = canDrainNow
        self.onDeferredWork = onDeferredWork
        self.allowsTextModel = allowsTextModel
        self.textModelPolicyRelay?.set(allowsTextModel)
    }

    #if os(iOS) && canImport(WatchConnectivity)
    private let transport: WatchConnectivityReceiveTransport
    #endif
    /// Owns `NotificationCenter` observer registrations (each token unregisters
    /// on its own deinit, so the actor needs no deinit isolation juggling).
    /// Lazy so observer closures capture `self` after init completes; forced on
    /// first `activate()`.
    private lazy var lifecycleObserverTokens: [ObserverToken] = {
        var tokens: [ObserverToken] = []
        let center = NotificationCenter.default
        #if os(iOS) && canImport(UIKit)
        tokens.append(ObserverToken(
            center.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                Task(priority: .utility) { [weak self] in
                    await self?.releaseModelMemory(reason: "memory_pressure")
                }
            }
        ))
        tokens.append(ObserverToken(
            center.addObserver(
                forName: UIDevice.batteryStateDidChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                Task(priority: .utility) { [weak self] in
                    await self?.handlePowerOrBatteryChange()
                }
            }
        ))
        #endif
        tokens.append(ObserverToken(
            center.addObserver(
                forName: ProcessInfo.thermalStateDidChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                Task(priority: .utility) { [weak self] in
                    await self?.handleThermalStateChange()
                }
            }
        ))
        tokens.append(ObserverToken(
            center.addObserver(
                forName: Notification.Name.NSProcessInfoPowerStateDidChange,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                Task(priority: .utility) { [weak self] in
                    await self?.handlePowerOrBatteryChange()
                }
            }
        ))
        tokens.append(ObserverToken(
            center.addObserver(
                forName: RecorderLiveNotifications.sessionDidChange,
                object: nil,
                queue: nil
            ) { [weak self] note in
                guard let session = note.userInfo?["session"] as? RecordingSession,
                      session.state == .stopped else { return }
                Task(priority: .utility) { [weak self] in
                    await self?.scheduleDrain()
                }
            }
        ))
        return tokens
    }()

    deinit {
        activeAutomaticDrainTask?.cancel()
        speechIdleUnloadTask?.cancel()
    }

    // MARK: - Construction

    /// Production wiring: app-owned model root, one shared execution gate,
    /// real adapters bound by availability (WhisperKit/MLXLLM when compiled
    /// in — verify `engineIdentifier` reads "whisperkit"/"mlx-lm", not the
    /// deterministic fallbacks), durable store + receive service, and the
    /// WCSession transport on iOS.
    public static func makeDefault(
        speechDescriptor: ModelDescriptor = PhoneAIModelCatalog.whisperLargeV3Turbo,
        textDescriptor: ModelDescriptor = PhoneAIModelCatalog.qwen3_1_7b_4bit,
        modelsRoot: URL? = nil,
        canDrainNow: @escaping @Sendable () async -> Bool = { true },
        onDeferredWork: @escaping @Sendable () -> Void = {},
        allowsTextModel: @escaping @Sendable () async -> Bool = { false }
    ) throws -> SessionCoordinator {
        let root = try modelsRoot ?? PhoneAI.modelsRootDirectory()
        let store = SQLiteArchiveStore()

        // Ingest→enqueue seam: fires once per fresh durable chunk, inside
        // the receive path after registry insert and before the ack. A
        // fresh enqueue also fires the drain relay (bound to the
        // coordinator below) so foreground-arriving work drains promptly
        // instead of waiting for the next lifecycle event (R1-7).
        let drainKick = DrainKickRelay()
        let receiveService = PhoneReceiveService(archiveStore: store) { metadata in
            do {
                if try await store.hasAnalysisJob(kind: .transcription, chunkID: metadata.id) == false {
                    try await store.enqueueAnalysisJob(AnalysisJob(kind: .transcription, chunkID: metadata.id))
                    drainKick.fire()
                }
            } catch {
                await store.record(DiagnosticsEvent(
                    subsystem: .lifecycle, severity: .error,
                    name: "integration.enqueue_failed",
                    payload: ["chunk_id": metadata.id.uuidString]
                ))
            }
        }

        let gate = ModelExecutionGate()
        let textPolicyRelay = AsyncBoolPolicyRelay(initial: allowsTextModel)
        let diagnostics: @Sendable (DiagnosticsEvent) -> Void = { event in
            Task { await store.record(event) }
        }
        let transcriber = try PhoneAI.makeSpeechAdapter(
            descriptor: speechDescriptor,
            modelsRoot: root,
            gate: gate,
            diagnostics: diagnostics
        )
        let intelligence = try PhoneAI.makeTextAdapter(
            descriptor: textDescriptor,
            modelsRoot: root,
            gate: gate,
            canExecuteModel: { await textPolicyRelay.evaluate() },
            diagnostics: diagnostics
        )
        let coordinator = SessionCoordinator(
            receiveService: receiveService,
            store: store,
            transcriber: transcriber,
            intelligence: intelligence,
            canDrainNow: canDrainNow,
            onDeferredWork: onDeferredWork,
            allowsTextModel: allowsTextModel,
            textModelPolicyRelay: textPolicyRelay
        )
        // Late-bind the kick — the receive hook is constructed before the
        // coordinator exists. A fired kick schedules one bounded drain
        // (coalesced with any pass already running). A kick dropped before
        // binding is harmless: `activate()` drains regardless.
        drainKick.set { [weak coordinator] in coordinator?.kickProcessing() }
        return coordinator
    }

    /// Injectable init for alternate stores/transports. The receive service
    /// must be constructed with its `onChunkStored` hook bound (or the
    /// caller must enqueue transcriptions itself).
    public init(
        receiveService: PhoneReceiveService,
        store: SQLiteArchiveStore,
        transcriber: SpeechTranscriptionAdapter,
        intelligence: TextIntelligenceAdapter,
        canDrainNow: @escaping @Sendable () async -> Bool = { true },
        onDeferredWork: @escaping @Sendable () -> Void = {},
        allowsTextModel: @escaping @Sendable () async -> Bool = { false }
    ) {
        self.receiveService = receiveService
        self.store = store
        self.transcriber = transcriber
        self.intelligence = intelligence
        self.canDrainNow = canDrainNow
        self.onDeferredWork = onDeferredWork
        self.allowsTextModel = allowsTextModel
        self.textModelPolicyRelay = nil
        self.runner = AnalysisJobRunner(dependencies: .init(
            archive: store,
            transcriber: transcriber,
            intelligence: intelligence,
            audioFileResolver: { [store] metadata in
                try? await store.audioFileURL(chunkID: metadata.id)
            },
            chunkMetadataResolver: { [store] id in
                try? await store.chunkMetadata(id: id)
            },
            diagnostics: { [store] event in
                Task { await store.record(event) }
            }
        ))
        #if os(iOS) && canImport(WatchConnectivity)
        self.transport = WatchConnectivityReceiveTransport(receiveService: receiveService)
        #endif
    }

    private init(
        receiveService: PhoneReceiveService,
        store: SQLiteArchiveStore,
        transcriber: SpeechTranscriptionAdapter,
        intelligence: TextIntelligenceAdapter,
        canDrainNow: @escaping @Sendable () async -> Bool,
        onDeferredWork: @escaping @Sendable () -> Void,
        allowsTextModel: @escaping @Sendable () async -> Bool,
        textModelPolicyRelay: AsyncBoolPolicyRelay
    ) {
        self.receiveService = receiveService
        self.store = store
        self.transcriber = transcriber
        self.intelligence = intelligence
        self.canDrainNow = canDrainNow
        self.onDeferredWork = onDeferredWork
        self.allowsTextModel = allowsTextModel
        self.textModelPolicyRelay = textModelPolicyRelay
        self.runner = AnalysisJobRunner(dependencies: .init(
            archive: store,
            transcriber: transcriber,
            intelligence: intelligence,
            audioFileResolver: { [store] metadata in
                try? await store.audioFileURL(chunkID: metadata.id)
            },
            chunkMetadataResolver: { [store] id in
                try? await store.chunkMetadata(id: id)
            },
            diagnostics: { [store] event in
                Task { await store.record(event) }
            }
        ))
        #if os(iOS) && canImport(WatchConnectivity)
        self.transport = WatchConnectivityReceiveTransport(receiveService: receiveService)
        #endif
    }

    /// Synchronously binds `WCSession.default.delegate` and activates
    /// WatchConnectivity. Call from `application(_:didFinishLaunchingWithOptions:)`
    /// so headless background wakes never miss incoming deliveries.
    public nonisolated func activateTransportSynchronously() {
        #if os(iOS) && canImport(WatchConnectivity)
        _ = transport.activate()
        #endif
    }

    // MARK: - Lifecycle

    /// Prepares durable state, activates WCSession (iOS), flushes pending
    /// deletion propagation, reconciles missed enqueues, then drains the
    /// queue. Idempotent — safe to call on every foreground.
    public func activate() async {
        _ = lifecycleObserverTokens // bind thermal, power, session & memory observers once
        #if os(iOS) && canImport(UIKit)
        await MainActor.run {
            UIDevice.current.isBatteryMonitoringEnabled = true
        }
        #endif
        do {
            try await receiveService.prepare()
        } catch {
            await emit(.error, "integration.prepare_failed", ["error": errorClass(error)])
            return
        }
        #if os(iOS) && canImport(WatchConnectivity)
        _ = transport.activate()
        transport.flushDeletionIntents()
        #endif
        await reconcilePendingTranscriptions()
        await retryTransientFailures()
        scheduleDrain()
    }

    /// Failed jobs are usually transient here (model not installed yet,
    /// inference attempted while backgrounded, memory pressure). Requeue
    /// those under the attempt cap so they finish without a manual step;
    /// a job that keeps failing stops after `maxAutomaticAttempts`.
    public func retryTransientFailures() async {
        guard let failed = try? await store.analysisJobs(state: .failed) else { return }
        for job in failed where !job.isReplacement && job.attemptCount < Self.maxAutomaticAttempts {
            var revived = job
            revived.state = .queued
            revived.updatedAt = Date()
            try? await store.updateAnalysisJob(revived)
        }
    }

    /// Stops the drain loop cooperatively (in-flight job completes; queued
    /// jobs persist for the next pass). Reserved for deliberate,
    /// process-lifetime shutdown (app teardown / account-reset class
    /// events) — the runner's `cancelled` flag is never reset, so this must
    /// NOT be used for routine events like a `BGProcessingTask` expiration
    /// (Task cancellation covers those; see `BackgroundAnalysisScheduler`).
    public func cancelProcessing() async {
        await runner.cancel()
    }

    /// Memory-pressure relief (R1-4): unloads BOTH engines through the
    /// shared execution gate — each unload waits out any in-flight
    /// inference, so it can never race a running job — and the engines
    /// lazily reload on their next `load`. Bound to
    /// `UIApplication.didReceiveMemoryWarningNotification` on iOS; other
    /// embedders can call it directly from their own pressure seam.
    /// Job outcomes are unaffected — only residency drops.
    /// Cancels any active opportunistic drain and unloads resident models
    /// when the app resigns active or enters the background. Prevents Metal
    /// background execution crashes (MLX) and background Jetsam OOM kills
    /// (WhisperKit) without setting the runner's permanent `cancelled` flag.
    public func pauseForBackground() async {
        activeAutomaticDrainTask?.cancel()
        activeAutomaticDrainTask = nil
        drainAgain = false
        speechIdleUnloadTask?.cancel()
        speechIdleUnloadTask = nil
        if speechModelMayBeLoaded {
            await transcriber.unloadEngine()
            speechModelMayBeLoaded = false
        }
        if textModelMayBeLoaded {
            await intelligence.unloadEngine()
            textModelMayBeLoaded = false
        }
    }

    public func releaseModelMemory(reason: String = "memory_pressure") async {
        speechIdleUnloadTask?.cancel()
        speechIdleUnloadTask = nil
        if speechModelMayBeLoaded {
            await transcriber.unloadEngine()
            speechModelMayBeLoaded = false
        }
        if textModelMayBeLoaded {
            await intelligence.unloadEngine()
            textModelMayBeLoaded = false
        }
        await emit(.warning, "integration.models_unloaded", ["reason": reason])
    }

    // MARK: - Ingest (data-path seam)

    /// Data-delivery seam (non-WC ingest): durable store → enqueue.
    /// The WC file path lands through `PhoneReceiveService` directly and
    /// reaches the same enqueue via the `onChunkStored` hook.
    public func ingestChunk(
        data: Data,
        metadata: AudioChunkMetadata
    ) async throws -> TransferAcknowledgment {
        try await receiveService.storeReceivedChunk(data: data, metadata: metadata)
    }

    /// File-delivery seam for phone-local capture: feeds the exact same
    /// `PhoneReceiveService.ingestReceivedFile` pipeline as WatchConnectivity
    /// (tombstone check → dedup → SHA-256 verification → atomic move into
    /// `RecorderArchive/chunks/` → SQLite registration → `onChunkStored`
    /// transcription enqueue + drain kick) and notifies live UI observers.
    public func ingestLocalChunkFile(
        at url: URL,
        metadata: AudioChunkMetadata
    ) async throws -> TransferAcknowledgment {
        let ack = try await receiveService.ingestReceivedFile(at: url, metadata: metadata)
        notifyChunkDidArrive(sessionID: metadata.sessionID)
        return ack
    }

    /// Persists a phone-local `RecordingSession` snapshot into the shared
    /// archive store and notifies live UI observers with `source: "phone"`.
    public func recordLocalSession(_ session: RecordingSession) async {
        do {
            try await store.upsertSession(session)
            notifyLocalSessionDidChange(session)
            if session.state == .stopped {
                scheduleDrain()
            }
        } catch {
            await emit(.error, "integration.local_session_upsert_failed", [
                "session_id": session.id.uuidString,
                "error": errorClass(error)
            ])
        }
    }

    private nonisolated func notifyChunkDidArrive(sessionID: UUID) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: RecorderLiveNotifications.chunkDidArrive,
                object: nil,
                userInfo: ["sessionID": sessionID]
            )
        }
    }

    private nonisolated func notifyLocalSessionDidChange(_ session: RecordingSession) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: RecorderLiveNotifications.sessionDidChange,
                object: nil,
                userInfo: ["session": session, "source": "phone"]
            )
        }
    }

    /// Ask the pipeline to make progress soon. Coalesced: repeated kicks
    /// fold into at most one extra pass after the current one. Nonisolated
    /// so UI/BG callers can fire without awaiting.
    public nonisolated func kickProcessing() {
        Task(priority: .utility) { await self.scheduleDrain() }
    }

    // MARK: - Analysis pipeline

    /// One bounded pass: drain transcription jobs → regroup every session
    /// that gained segments or still holds ungrouped ones → drain the
    /// intelligence jobs that regrouping enqueued.
    /// Serialized via `acquireDrainSlot()` so concurrent callers (manual tap,
    /// automatic chunk kick, BGProcessingTask) never interleave or unload an
    /// engine while another pass is actively using it.
    public func processAnalysisQueue(
        maxJobsPerKind: Int = 24,
        isManual: Bool = false,
        retryBefore: Date = Date()
    ) async -> DrainSummary {
        guard await acquireDrainSlot() else { return DrainSummary() }
        defer { releaseDrainSlot() }
        if Task.isCancelled { return DrainSummary() }

        speechIdleUnloadTask?.cancel()
        speechIdleUnloadTask = nil

        if !isManual, !(await canContinueAutomaticWork()) {
            return DrainSummary()
        }

        var summary = DrainSummary()
        let activity = AnalysisActivityReporter.shared
        defer { activity.setPhase(.idle) }

        // Phase 1 — transcription drain; track which sessions gained output.
        var dirtySessions = Set<UUID>()
        let speechReady = await transcriber.readiness() == .ready
        var transcriptionTotal = speechReady ? await queuedJobCount(kind: .transcription) : 0
        var scanBatchTotal: Int?
        while speechReady, summary.transcriptionJobs < maxJobsPerKind, !Task.isCancelled {
            if transcriptionTotal > 0 {
                let current = summary.transcriptionJobs + 1
                transcriptionTotal = min(max(transcriptionTotal, current), maxJobsPerKind)
                activity.setPhase(.transcribing(current: current, total: transcriptionTotal))
            }
            if !isManual {
                guard await canContinueAutomaticWork() else { break }
                if summary.transcriptionJobs > 0 {
                    await thermalCooldownIfNeeded()
                    if Task.isCancelled { break }
                }
            }
            let job: AnalysisJob?
            do {
                // Check the regular queue between *every* clip. Finish normal
                // regrouping and summaries before opening a scan batch when active.
                if let next = try await store.nextAnalysisJob(kind: .transcription) {
                    // New clips go first. Try each pending replacement at most
                    // once per drain opportunity, even across automatic passes.
                    if next.needsSpeakers {
                        guard next.updatedAt < retryBefore, await speakerModelsInstalled() else { break }
                    }
                    scanBatchTotal = nil
                    job = try await runner.runNextQueuedJob(kind: .transcription)
                } else if let request = try await store.nextAnalysisJob(kind: .retranscription) {
                    guard !request.needsSpeakers || request.updatedAt < retryBefore,
                          await speakerModelsInstalled() else { break }
                    let current = summary.transcriptionJobs + 1
                    let remaining = await queuedJobCount(kind: .retranscription)
                    activity.setPhase(.transcribing(current: current, total: current + max(0, remaining - 1)))
                    job = try await runner.runNextQueuedJob(kind: .retranscription)
                } else {
                    guard scanBatchTotal != nil || summary.transcriptionJobs == 0,
                          let scan = try await store.nextAnalysisJob(kind: .voiceScan),
                          !scan.needsSpeakers || scan.updatedAt < retryBefore,
                          await speakerModelsInstalled()
                    else { break }
                    if await allowsTextModel(), await intelligence.readiness() == .ready,
                       try await store.nextAnalysisJob(kind: .intelligence) != nil { break }
                    if scanBatchTotal == nil {
                        scanBatchTotal = min(maxJobsPerKind, await queuedJobCount(kind: .voiceScan))
                    }
                    let current = summary.transcriptionJobs + 1
                    activity.setPhase(.transcribing(current: current, total: max(current, scanBatchTotal ?? current)))
                    job = try await runner.runNextQueuedJob(kind: .voiceScan)
                }
            } catch {
                await emit(.error, "integration.drain_error", ["kind": "transcription", "error": errorClass(error)])
                break
            }
            guard let job else { break }
            speechModelMayBeLoaded = true
            summary.transcriptionJobs += 1
            if job.state == .succeeded, let chunkID = job.chunkID,
               let metadata = try? await store.chunkMetadata(id: chunkID) {
                dirtySessions.insert(metadata.sessionID)
            }
            notifyAnalysisDidChange()
        }

        // Phases 2–3 need the GPU-backed text model; when it isn't allowed
        // (app backgrounded or inactive) they wait for the next foreground pass.
        // Also unload WhisperKit immediately when backgrounded so we never
        // hold ~1+ GB resident in the background across Jetsam checks.
        guard !Task.isCancelled, await allowsTextModel() else {
            await unloadSpeechEngineIfLoaded()
            await emit(.info, "integration.drain_completed", [
                "transcription_jobs": "\(summary.transcriptionJobs)",
                "text_phases": "deferred_background",
            ])
            return summary
        }

        if !isManual, !(await canContinueAutomaticWork()) {
            return summary
        }

        // Phase 2 — regroup dirty sessions + any session holding ungrouped
        // segments + stopped sessions (or manual pass) with provisional groups.
        var regroupSet = dirtySessions
        if let ungrouped = try? await store.sessionIDsWithUngroupedSegments() {
            regroupSet.formUnion(ungrouped)
        }
        if let sessions = try? await store.sessions() {
            for session in sessions {
                let groups = (try? await store.conversationGroups(sessionID: session.id)) ?? []
                if session.state == .stopped, groups.contains(where: \.isProvisional) {
                    regroupSet.insert(session.id)
                } else if isManual, !groups.isEmpty {
                    regroupSet.insert(session.id)
                }
            }
        }
        if !regroupSet.isEmpty { activity.setPhase(.organizing) }
        for sessionID in regroupSet where !Task.isCancelled {
            guard await allowsTextModel() else { break }
            if !isManual, !(await canContinueAutomaticWork()) { break }
            do {
                let enqueued = try await regroup(sessionID: sessionID, includeProvisional: isManual)
                summary.regroupedSessions += 1
                summary.enqueuedIntelligence += enqueued
                notifyAnalysisDidChange()
            } catch is CancellationError {
                break
            } catch {
                await emit(.error, "integration.regroup_error", [
                    "session_id": sessionID.uuidString, "error": errorClass(error),
                ])
            }
        }

        // Phase 3 — intelligence drain (includes jobs enqueued in phase 2).
        // Unload WhisperKit ONLY when an intelligence job will actually run
        // so both models are never co-resident while avoiding per-minute
        // WhisperKit reloads during live capture.
        let textReady = await intelligence.readiness() == .ready
        let hasQueuedIntelligence: Bool
        if textReady, await allowsTextModel() {
            hasQueuedIntelligence = (try? await store.nextAnalysisJob(kind: .intelligence)) != nil
        } else {
            hasQueuedIntelligence = false
        }
        if hasQueuedIntelligence {
            await prepareForTextModelLoad()
        }
        var intelligenceTotal = hasQueuedIntelligence ? await queuedJobCount(kind: .intelligence) : 0
        while hasQueuedIntelligence, summary.intelligenceJobs < maxJobsPerKind, !Task.isCancelled {
            if scanBatchTotal != nil, (try? await store.nextAnalysisJob(kind: .transcription)) != nil { break }
            let current = summary.intelligenceJobs + 1
            intelligenceTotal = min(max(intelligenceTotal, current), maxJobsPerKind)
            activity.setPhase(.summarizing(current: current, total: intelligenceTotal))
            guard await allowsTextModel() else { break }
            if !isManual {
                guard await canContinueAutomaticWork() else { break }
                if summary.intelligenceJobs > 0 {
                    await thermalCooldownIfNeeded()
                    if Task.isCancelled { break }
                }
            }
            guard await allowsTextModel() else { break }
            let job: AnalysisJob?
            do {
                job = try await runner.runNextQueuedJob(kind: .intelligence)
            } catch {
                await emit(.error, "integration.drain_error", ["kind": "intelligence", "error": errorClass(error)])
                break
            }
            guard let job else { break }
            textModelMayBeLoaded = true
            summary.intelligenceJobs += 1
            notifyAnalysisDidChange()
            if job.state == .cancelled { break }
        }

        // Pass end (R1-4): release the text engine's residency whenever it
        // ran so a following transcription phase starts with no text model
        // resident. If the app left foreground during the pass, unload
        // WhisperKit immediately too; otherwise schedule an idle unload timer.
        if textModelMayBeLoaded {
            await intelligence.unloadEngine()
            textModelMayBeLoaded = false
        }
        if await allowsTextModel() {
            scheduleSpeechIdleUnloadIfNeeded()
        } else {
            await unloadSpeechEngineIfLoaded()
        }

        await emit(.info, "integration.drain_completed", [
            "transcription_jobs": "\(summary.transcriptionJobs)",
            "intelligence_jobs": "\(summary.intelligenceJobs)",
            "regrouped_sessions": "\(summary.regroupedSessions)",
            "enqueued_intelligence": "\(summary.enqueuedIntelligence)",
        ])
        return summary
    }

    /// Manual user-triggered pass ("Process now"): reconciles any stored clips
    /// missing jobs, requeues failed jobs without spawning a competing drain
    /// task, then runs a serialized drain and notifies listeners.
    public func runManualProcessing(maxJobsPerKind: Int = 24) async -> DrainSummary {
        await reconcilePendingTranscriptions()
        _ = await requeueFailedJobs(kind: .transcription, triggerDrain: false)
        _ = await requeueFailedJobs(kind: .intelligence, triggerDrain: false)
        let summary = await processAnalysisQueue(maxJobsPerKind: maxJobsPerKind, isManual: true)
        notifyAnalysisDidChange()
        return summary
    }

    private func prepareForTextModelLoad() async {
        await unloadSpeechEngineIfLoaded()
        textModelMayBeLoaded = true
    }

    private func unloadSpeechEngineIfLoaded() async {
        speechIdleUnloadTask?.cancel()
        speechIdleUnloadTask = nil
        guard speechModelMayBeLoaded else { return }
        await transcriber.unloadEngine()
        speechModelMayBeLoaded = false
    }

    private func scheduleSpeechIdleUnloadIfNeeded() {
        speechIdleUnloadTask?.cancel()
        guard speechModelMayBeLoaded else {
            speechIdleUnloadTask = nil
            return
        }
        speechIdleUnloadTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: Self.speechIdleUnloadDelay)
            guard !Task.isCancelled else { return }
            await self?.unloadSpeechIfIdle()
        }
    }

    private func unloadSpeechIfIdle() async {
        guard !drainInFlight, speechModelMayBeLoaded else { return }
        let hasQueuedSpeech = (try? await store.nextAnalysisJob(kind: .transcription)) != nil
        guard !hasQueuedSpeech else { return }
        await transcriber.unloadEngine()
        speechModelMayBeLoaded = false
        speechIdleUnloadTask = nil
    }

    private func handleThermalStateChange() async {
        let state = ProcessInfo.processInfo.thermalState
        if state == .serious || state == .critical {
            await releaseModelMemory(reason: "thermal_throttle")
        } else {
            scheduleDrain()
        }
    }

    private func handlePowerOrBatteryChange() async {
        guard !(await shouldPauseForLowPowerMode()) else { return }
        scheduleDrain()
    }

    private func canContinueAutomaticWork() async -> Bool {
        let thermalState = ProcessInfo.processInfo.thermalState
        if thermalState == .serious || thermalState == .critical {
            await releaseModelMemory(reason: "thermal_throttle")
            await emit(.warning, "integration.drain_paused_thermal", [
                "state": "\(thermalState.rawValue)"
            ])
            onDeferredWork()
            return false
        }
        if await shouldPauseForLowPowerMode() {
            await emit(.info, "integration.drain_paused_low_power", [:])
            onDeferredWork()
            return false
        }
        return true
    }

    private func thermalCooldownIfNeeded() async {
        if ProcessInfo.processInfo.thermalState == .fair {
            try? await Task.sleep(for: Self.fairThermalCooldown)
        }
    }

    private func shouldPauseForLowPowerMode() async -> Bool {
        guard ProcessInfo.processInfo.isLowPowerModeEnabled else { return false }
        return !(await isPluggedIn())
    }

    private func isPluggedIn() async -> Bool {
        #if os(iOS) && canImport(UIKit)
        return await MainActor.run {
            if !UIDevice.current.isBatteryMonitoringEnabled {
                UIDevice.current.isBatteryMonitoringEnabled = true
            }
            let state = UIDevice.current.batteryState
            return state == .charging || state == .full
        }
        #else
        return true
        #endif
    }

    private func acquireDrainSlot() async -> Bool {
        if Task.isCancelled { return false }
        if !drainInFlight {
            drainInFlight = true
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                if !drainInFlight {
                    drainInFlight = true
                    continuation.resume(returning: true)
                    return
                }
                drainWaiters.append((waiterID, continuation))
            }
        } onCancel: {
            Task { await self.cancelDrainWaiter(id: waiterID) }
        }
    }

    private func cancelDrainWaiter(id: UUID) {
        guard let index = drainWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = drainWaiters.remove(at: index)
        waiter.continuation.resume(returning: false)
    }

    private func releaseDrainSlot() {
        if !drainWaiters.isEmpty {
            let next = drainWaiters.removeFirst()
            next.continuation.resume(returning: true)
        } else {
            drainInFlight = false
        }
    }

    private nonisolated func notifyAnalysisDidChange() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: RecorderLiveNotifications.analysisDidChange, object: nil)
        }
    }

    /// Re-derives groups for one session from ALL live segments (across
    /// chunk boundaries), reconciles against persisted groups by overlap,
    /// upserts, and enqueues metadata jobs for new/membership-changed
    /// groups. Persisted generated metadata stays verbatim; per-field user
    /// overrides are honored at read time by `effectiveMetadata` — regrouping
    /// never touches override rows.
    private func regroup(sessionID: UUID, includeProvisional: Bool) async throws -> Int {
        let segments = try await store.transcriptSegments(sessionID: sessionID)
        let existing = try await store.conversationGroups(sessionID: sessionID)
        let session = try? await store.session(id: sessionID)
        let isLiveSession = session.map {
            $0.state == .recording || $0.state == .paused || $0.state == .interrupted
        } ?? false
        let allowModelRefinement = includeProvisional || !isLiveSession

        var proposals = try await intelligence.proposeConversationGroups(
            sessionID: sessionID,
            segments: segments,
            allowModelRefinement: allowModelRefinement,
            beforeModelLoad: { [weak self] in
                await self?.prepareForTextModelLoad()
            }
        )
        if session?.state == .stopped {
            for index in proposals.indices {
                proposals[index].isProvisional = false
            }
        }
        let plan = ConversationRegrouping.plan(
            proposals: proposals,
            existing: existing,
            includeProvisional: includeProvisional
        )
        for id in plan.disbandedIDs {
            try await store.disbandConversationGroup(conversationID: id)
        }
        for group in plan.upserts {
            try await store.upsertConversationGroup(group)
        }
        var enqueuedIDs = Set<UUID>()
        for conversationID in plan.intelligenceTargets {
            try await store.enqueueAnalysisJob(
                AnalysisJob(kind: .intelligence, conversationID: conversationID)
            )
            enqueuedIDs.insert(conversationID)
        }
        if includeProvisional {
            // Manual processing also fills in any settled group that never
            // received metadata (e.g., settled before the text model installed).
            let currentGroups = try await store.conversationGroups(sessionID: sessionID)
            for group in currentGroups where !enqueuedIDs.contains(group.id) {
                if try await store.generatedMetadata(conversationID: group.id) == nil {
                    try await store.enqueueAnalysisJob(
                        AnalysisJob(kind: .intelligence, conversationID: group.id)
                    )
                    enqueuedIDs.insert(group.id)
                }
            }
        }
        return enqueuedIDs.count
    }

    /// Restart/crash safety net: enqueues a transcription job for every
    /// stored chunk that has no job row in ANY state, and revives jobs the
    /// runner left `.cancelled` for still-live targets (e.g. a BG-task
    /// expiration cancelled the drain).
    public func reconcilePendingTranscriptions() async {
        do {
            let sessionIDs = Set(try await store.sessionIDsWithStoredChunks())
            for sessionID in sessionIDs {
                for chunk in await receiveService.receivedChunks(sessionID: sessionID) {
                    // Only stored (playable) chunks — expired/quarantined
                    // ones must not mint doomed jobs on every activate.
                    guard try await store.audioFileURL(chunkID: chunk.id) != nil else { continue }
                    if try await store.hasAnalysisJob(kind: .transcription, chunkID: chunk.id) == false {
                        try await store.enqueueAnalysisJob(
                            AnalysisJob(kind: .transcription, chunkID: chunk.id)
                        )
                    }
                }
            }
            // Cancelled jobs are not verdicts — a BG expiration or app kill
            // put them there. Requeue so the work isn't orphaned.
            for job in try await store.analysisJobs(state: .cancelled) where !job.isReplacement {
                let targetAlive: Bool
                if let chunkID = job.chunkID {
                    // Playable file = still-live chunk (tombstoned and
                    // expired chunks return nil → not revived).
                    targetAlive = try await store.audioFileURL(chunkID: chunkID) != nil
                } else if let conversationID = job.conversationID {
                    targetAlive = try await store.transcriptSegments(conversationID: conversationID).isEmpty == false
                } else {
                    targetAlive = false
                }
                guard targetAlive else { continue }
                var revived = job
                revived.state = .queued
                revived.updatedAt = Date()
                try await store.updateAnalysisJob(revived)
            }
        } catch {
            await emit(.error, "integration.reconcile_error", ["error": errorClass(error)])
        }
    }

    /// Requeues `.failed` jobs of a kind — call after a model install makes
    /// the previously-failing input runnable. Bounded to explicit calls so a
    /// permanently-broken chunk can't spin; attempt history is preserved.
    public func requeueFailedJobs(kind: AnalysisJobKind, triggerDrain: Bool = true) async -> Int {
        guard let failed = try? await store.analysisJobs(state: .failed) else { return 0 }
        var requeued = 0
        for job in failed where job.kind == kind {
            var revived = job
            revived.state = .queued
            revived.updatedAt = Date()
            do {
                try await store.updateAnalysisJob(revived)
                requeued += 1
            } catch { break }
        }
        if triggerDrain && requeued > 0 { scheduleDrain() }
        return requeued
    }

    public func retranscribe(chunkIDs: [UUID]) async throws {
        guard await speakerModelsInstalled() else { throw RecorderError.modelNotReady }
        try await store.enqueueRetranscription(chunkIDs: chunkIDs)
        scheduleDrain()
    }

    public func startVoiceScan(expectedCount: Int) async throws {
        guard await speakerModelsInstalled() else { throw RecorderError.modelNotReady }
        try await store.beginVoiceScan(expectedCount: expectedCount)
        scheduleDrain()
    }

    private func scheduleDrain() {
        guard !drainScheduled else {
            drainAgain = true
            return
        }
        drainScheduled = true
        activeAutomaticDrainTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.runAutomaticDrainLoop()
        }
    }

    private func runAutomaticDrainLoop() async {
        defer {
            drainScheduled = false
            activeAutomaticDrainTask = nil
        }
        let retryBefore = Date()
        var again = true
        while again && !Task.isCancelled {
            guard await self.canDrainNow() else {
                drainAgain = false
                onDeferredWork()
                return
            }
            drainAgain = false
            let summary = await self.processAnalysisQueue(retryBefore: retryBefore)
            if Task.isCancelled { return }
            let ran = summary.transcriptionJobs + summary.intelligenceJobs
            let remaining = await self.queuedJobCount()
            again = self.drainAgain || (ran > 0 && remaining > 0)
        }
    }

    // MARK: - Deletion + lifecycle

    /// Records a user deletion, cascades tombstones, and immediately pushes
    /// the discard set to the watch outbox. Delayed deliveries of deleted
    /// ids are answered `.tombstoned` and never resurrect content.
    public func applyDeletion(_ intent: DeletionIntent) async throws {
        try await store.applyDeletionIntent(intent)
        flushDeletionIntents()
        // Deletion may orphan groups (segments removed) — regroup the
        // affected sessions on the next pass.
        scheduleDrain()
    }

    /// Pushes unpropagated deletion intents to the watch — call after
    /// deletions and on lifecycle transitions (activation/foreground).
    /// Nonisolated: the transport owns its own queueing.
    public nonisolated func flushDeletionIntents() {
        #if os(iOS) && canImport(WatchConnectivity)
        transport.flushDeletionIntents()
        #endif
    }

    // MARK: - Model installs

    public func installSpeechModel() async throws {
        try await transcriber.installModel()
    }
    public func installTextModel() async throws {
        try await intelligence.installModel()
    }

    /// Speaker-separation models live next to the installed speech model.
    /// False until the speech model is installed.
    public func speakerModelsInstalled() async -> Bool {
        guard let speech = await transcriber.resolvedInstallDirectory() else { return false }
        return SpeakerModels.isInstalled(forSpeechInstall: speech)
    }

    /// Explicit user action only (part of "Install models").
    public func installSpeakerModels() async throws {
        // Must be the resolved absolute folder: the stored path can be relative,
        // which resolved against "/" and failed with a permission error.
        guard let speech = await transcriber.resolvedInstallDirectory() else {
            throw RecorderError.modelNotReady
        }
        try await SpeakerModels.install(forSpeechInstall: speech)
        await emit(.info, "integration.speaker_models_installed", [:])
        scheduleDrain()
    }
    public func cancelModelInstalls() async {
        await transcriber.cancelInstall()
        await intelligence.cancelInstall()
    }
    public func speechInstallSnapshots() async -> AsyncStream<ModelInstallSnapshot> {
        await transcriber.installSnapshots()
    }
    public func textInstallSnapshots() async -> AsyncStream<ModelInstallSnapshot> {
        await intelligence.installSnapshots()
    }
    public func speechInstallSnapshot() async -> ModelInstallSnapshot {
        await transcriber.installSnapshot()
    }
    public func textInstallSnapshot() async -> ModelInstallSnapshot {
        await intelligence.installSnapshot()
    }

    // MARK: - Status/read seam for the app shell

    public nonisolated var speechEngineIdentifier: String { transcriber.engineIdentifier }
    public nonisolated var textEngineIdentifier: String { intelligence.engineIdentifier }

    public func transcriptionReadiness() async -> ModelReadinessState {
        await transcriber.readiness()
    }
    public func intelligenceReadiness() async -> ModelReadinessState {
        await intelligence.readiness()
    }

    public nonisolated var voiceStore: SQLiteArchiveStore { store }

    /// The store through the promoted protocol — the app's read/write seam
    /// for sessions, groups, effective metadata, overrides, search,
    /// retention, jobs, and diagnostics. Nonisolated because `store` is a
    /// thread-safe actor constant; callers never block on coordinator work
    /// just to look up audio files or read the archive.
    public nonisolated func archiveStore() -> any ExtendedArchiveStoreProtocol {
        store
    }

    public nonisolated func receivedChunks(sessionID: UUID) async -> [AudioChunkMetadata] {
        await receiveService.receivedChunks(sessionID: sessionID)
    }

    /// Queued analysis work remaining — the BG scheduler uses this to decide
    /// whether another OS window is needed after its pass.
    public func queuedJobCount() async -> Int {
        (try? await store.analysisJobs(state: .queued).count) ?? 0
    }

    private func queuedJobCount(kind: AnalysisJobKind) async -> Int {
        ((try? await store.analysisJobs(state: .queued)) ?? []).filter { $0.kind == kind }.count
    }

    /// Public diagnostics sink for integration-layer callers (BG scheduler).
    public func recordDiagnostic(name: String, payload: [String: String]) async {
        await emit(.warning, name, payload)
    }

    /// Structured non-content diagnostics for Gate A (counts, states, error
    /// classes only — never audio or transcript payloads).
    public func diagnosticsReport(limit: Int = 500) async throws -> DiagnosticsReport {
        var system = utsname()
        uname(&system)
        let model = withUnsafePointer(to: &system.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        return try await store.diagnosticsReport(deviceModel: model, osVersion: osVersion, limit: limit)
    }

    // MARK: - Diagnostics

    private func emit(
        _ severity: DiagnosticsSeverity,
        _ name: String,
        _ payload: [String: String]
    ) async {
        await store.record(DiagnosticsEvent(subsystem: .lifecycle, severity: severity, name: name, payload: payload))
    }

    private func errorClass(_ error: Error) -> String {
        String(describing: type(of: error))
    }
}

/// Thread-safe late-bound drain trigger — the `onChunkStored` receive hook is
/// built before the coordinator exists, so `makeDefault` binds the target
/// after init. Firing is synchronous and cheap (spawns one coalesced drain Task).
private final class DrainKickRelay: Sendable {
    private let lock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    func set(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { $0 = handler }
    }

    func fire() {
        let handler = lock.withLock { $0 }
        handler?()
    }
}

/// Thread-safe mutable async boolean policy relay shared between
/// `SessionCoordinator` and its speech/text adapters so `setDrainPolicy`
/// updates propagate everywhere without races.
private final class AsyncBoolPolicyRelay: Sendable {
    private let lock: OSAllocatedUnfairLock<@Sendable () async -> Bool>

    init(initial: @escaping @Sendable () async -> Bool) {
        self.lock = OSAllocatedUnfairLock(initialState: initial)
    }

    func set(_ policy: @escaping @Sendable () async -> Bool) {
        lock.withLock { $0 = policy }
    }

    func evaluate() async -> Bool {
        let policy = lock.withLock { $0 }
        return await policy()
    }
}

/// Owns a `NotificationCenter` observer registration and unregisters it on
/// deinit — lets the actor hold a registration without deinit isolation
/// concerns (`NotificationCenter` observers must be removed eventually).
private final class ObserverToken: @unchecked Sendable {
    private let observer: NSObjectProtocol
    init(_ observer: NSObjectProtocol) { self.observer = observer }
    deinit { NotificationCenter.default.removeObserver(observer) }
}
