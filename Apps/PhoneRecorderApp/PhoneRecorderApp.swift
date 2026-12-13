import os
import SwiftUI
import UIKit
import RecorderContracts
import PhoneAI
import PhoneIntegration
import PhoneStorage

/// Synchronously late-bound policy relay so `SessionCoordinator.makeDefault`
/// receives its `onDeferredWork` closure before any async work or `WCSession`
/// delivery can trigger a drain.
private final class DrainPolicyRelay: Sendable {
    private let lock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    func bind(onDeferredWork: @escaping @Sendable () -> Void) {
        lock.withLock { $0 = onDeferredWork }
    }

    func deferWork() {
        let handler = lock.withLock { $0 }
        handler?()
    }
}

/// App-shell model: owns the integration coordinator, BGProcessingTask
/// registration, model-install progress, manual processing feedback, and live
/// counts read from the archive through `ExtendedArchiveStoreProtocol`.
@MainActor
final class PhoneRecorderModel: ObservableObject {
    /// Eagerly initialized from `PhoneRecorderAppDelegate.didFinishLaunchingWithOptions`
    /// so `BGTaskScheduler.shared.register` and `WCSession.default.delegate`
    /// are ALWAYS registered before launch completes — including on headless
    /// background wakes.
    static let shared = PhoneRecorderModel()

    let coordinator: SessionCoordinator?
    let phoneCapture: PhoneCaptureService?
    #if os(iOS)
    private let bgScheduler: BackgroundAnalysisScheduler?
    #endif

    @Published var speechReadiness: ModelReadinessState = .notInstalled
    @Published var textReadiness: ModelReadinessState = .notInstalled
    @Published var speechProgress: Double = 0
    @Published var textProgress: Double = 0
    @Published var speechDownloadedBytes: Int64 = 0
    @Published var speechExpectedBytes: Int64?
    @Published var textDownloadedBytes: Int64 = 0
    @Published var textExpectedBytes: Int64?
    @Published var speechFailureReason: String?
    @Published var textFailureReason: String?

    @Published var queuedJobs = 0
    /// Clips still waiting for (or in) transcription.
    @Published var pendingTranscriptions = 0
    @Published private(set) var failedReplacements = Set<UUID>()
    @Published private(set) var replacingChunks = Set<UUID>()
    /// Conversations still waiting for (or in) a title and summary.
    @Published var pendingSummaries = 0
    @Published var failedJobs = 0
    @Published var sessionCount = 0
    @Published var chunkCount = 0
    @Published var groupCount = 0
    @Published var engineLabel = ""

    @Published var isInstalling = false
    @Published var installStage: String?
    @Published var isProcessing = false
    /// Live pipeline stage (transcribing 1 of 3, preparing the speech model…)
    /// for both manual and automatic processing.
    @Published var analysisActivity: AnalysisActivity = .idle
    @Published var statusMessage: String?
    @Published var lastError: String?
    @Published var recentJobError: FriendlyError?
    @Published var isRetryingFailedJobs = false
    @Published var lastDrain = ""

    // MARK: - Phone-local capture state
    @Published private(set) var phoneSession: RecordingSession?
    @Published private(set) var phoneFinalizedCount = 0
    @Published private(set) var phoneArchivedCount = 0
    @Published private(set) var phonePendingIngestCount = 0
    @Published private(set) var phoneCaptureBusy = false
    @Published var phoneCaptureError: String?
    @Published private(set) var microphonePermission: PhoneMicrophonePermission = PhoneCaptureService.microphonePermission()

    let live: LiveRecordingStatus
    private nonisolated(unsafe) var notificationObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var phoneCaptureObserverTask: Task<Void, Never>?
    private nonisolated(unsafe) var refreshTask: Task<Void, Never>?
    private var isForegroundActive = false

    var isPhoneRecording: Bool {
        phoneSession?.state == .recording
    }

    /// Speaker-separation models (installed with "Install models").
    @Published var speakerModelsReady = false
    @Published var voiceScan: VoiceScanStatus?
    @Published var scanError: String?

    func refreshScan() async {
        #if DEBUG
        if UIFixtures.isEnabled { applyFixtureStatus(); return }
        #endif
        guard let coordinator else { scanError = Self.storageUnavailableMessage; return }
        do {
            voiceScan = try await coordinator.voiceStore.voiceScanStatus()
        } catch { scanError = "Couldn’t check older recordings." }
    }

    func changeScan(starting count: Int?) {
        scanError = nil
        #if DEBUG
        if UIFixtures.isEnabled {
            voiceScan = count.map { .scanning(completed: 12, total: $0) } ?? .ready(eligible: 30, missing: 2)
            return
        }
        #endif
        guard let coordinator else { return }
        Task {
            do {
                if let count { try await coordinator.startVoiceScan(expectedCount: count) }
                else { try await coordinator.voiceStore.cancelVoiceScan() }
            } catch { scanError = "Couldn’t update the scan. Try again." }
            await refreshScan()
        }
    }

    var scanInProgress: Bool {
        if case .scanning = voiceScan { return true }
        return false
    }

    var allModelsReady: Bool {
        speechReadiness == .ready && textReadiness == .ready && speakerModelsReady
    }

    private init() {
        isForegroundActive = UIApplication.shared.applicationState == .active
        let policyRelay = DrainPolicyRelay()
        // Never run WhisperKit/MLX drains opportunistically in the background
        // (even during live recording): holding ~1+ GB of CoreML/Metal memory
        // while backgrounded triggers iOS Jetsam OOM kills, and Metal GPU calls
        // outside `.active` abort with SIGABRT. Chunks archive durably and
        // drain automatically when foregrounded or via bounded BGProcessingTask.
        let createdCoordinator = try? SessionCoordinator.makeDefault(
            canDrainNow: {
                await MainActor.run { UIApplication.shared.applicationState == .active }
            },
            onDeferredWork: {
                policyRelay.deferWork()
            },
            // Only the MLX text model uses the GPU → strictly `.active`
            // (never `.inactive` during screen-lock transition or `.background`).
            allowsTextModel: {
                await MainActor.run { UIApplication.shared.applicationState == .active }
            }
        )

        if let coordinator = createdCoordinator {
            self.coordinator = coordinator
            coordinator.activateTransportSynchronously()
            let phoneCapture = PhoneCaptureService(
                coordinator: coordinator,
                beforeActivateAudioSession: {
                    await MainActor.run {
                        BackgroundKeepAlive.shared.stop(deactivateSession: false)
                    }
                }
            )
            self.phoneCapture = phoneCapture
            live = LiveRecordingStatus(coordinator: coordinator, phoneCapture: phoneCapture)
            #if os(iOS)
            let scheduler = BackgroundAnalysisScheduler(coordinator: coordinator)
            scheduler.register()
            bgScheduler = scheduler
            #endif
            engineLabel = "Speech: \(Self.engineDisplayName(coordinator.speechEngineIdentifier)) · Text: \(Self.engineDisplayName(coordinator.textEngineIdentifier))"
            #if os(iOS)
            policyRelay.bind(onDeferredWork: { scheduler.schedule() })
            #else
            policyRelay.bind(onDeferredWork: {})
            #endif
        } else {
            coordinator = nil
            phoneCapture = nil
            live = LiveRecordingStatus(coordinator: nil)
            #if os(iOS)
            bgScheduler = nil
            #endif
            lastError = "No Touch couldn't open its storage. Restart the app. If this keeps happening, make sure your \(DeviceNaming.current) has free space."
        }

        let center = NotificationCenter.default
        notificationObservers.append(center.addObserver(
            forName: AnalysisActivityReporter.didChange, object: nil, queue: .main
        ) { [weak self] note in
            let activity = note.userInfo?["activity"] as? AnalysisActivity ?? .idle
            Task { @MainActor in
                self?.analysisActivity = activity
            }
        })
        notificationObservers.append(center.addObserver(
            forName: RecorderLiveNotifications.analysisDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isForegroundActive else { return }
                self.scheduleRefresh()
            }
        })
        notificationObservers.append(center.addObserver(
            forName: RecorderLiveNotifications.chunkDidArrive, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isForegroundActive else { return }
                await self.refreshPhoneCaptureCounts()
                self.scheduleRefresh()
            }
        })

        if let phoneCapture {
            phoneCaptureObserverTask = Task { [weak self, phoneCapture] in
                await self?.refreshPhoneCaptureState()
                for await update in phoneCapture.stateUpdates() {
                    guard let self else { break }
                    self.phoneSession = update
                    self.microphonePermission = PhoneCaptureService.microphonePermission()
                    if self.isForegroundActive {
                        await self.refreshPhoneCaptureCounts()
                    }
                }
            }
        }

        Task { await observeInstalls() }
        Task { [weak self] in
            await self?.coordinator?.activate()
            await self?.phoneCapture?.activate()
            await self?.refreshPhoneCaptureState()
            if self?.isForegroundActive == true {
                await self?.refresh()
            }
        }
    }

    deinit {
        refreshTask?.cancel()
        phoneCaptureObserverTask?.cancel()
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func scheduleRefresh(debounceMilliseconds: UInt64 = 200) {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            if debounceMilliseconds > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMilliseconds))
            }
            guard !Task.isCancelled, let self, self.isForegroundActive else { return }
            await self.refresh()
        }
    }

    private func observeInstalls() async {
        guard let coordinator else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [weak self] in
                for await snapshot in await coordinator.speechInstallSnapshots() {
                    await MainActor.run {
                        self?.applySpeechSnapshot(snapshot)
                    }
                }
            }
            group.addTask { [weak self] in
                for await snapshot in await coordinator.textInstallSnapshots() {
                    await MainActor.run {
                        self?.applyTextSnapshot(snapshot)
                    }
                }
            }
        }
    }

    private func applySpeechSnapshot(_ snapshot: ModelInstallSnapshot) {
        speechReadiness = snapshot.state
        speechProgress = snapshot.progress
        speechDownloadedBytes = snapshot.downloadedBytes
        speechExpectedBytes = snapshot.expectedBytes
        speechFailureReason = snapshot.failureReason
    }

    private func applyTextSnapshot(_ snapshot: ModelInstallSnapshot) {
        textReadiness = snapshot.state
        textProgress = snapshot.progress
        textDownloadedBytes = snapshot.downloadedBytes
        textExpectedBytes = snapshot.expectedBytes
        textFailureReason = snapshot.failureReason
    }

    func refresh() async {
        #if DEBUG
        if UIFixtures.isEnabled {
            applyFixtureStatus()
            return
        }
        #endif
        guard let coordinator else { return }
        let store = coordinator.archiveStore()
        applySpeechSnapshot(await coordinator.speechInstallSnapshot())
        applyTextSnapshot(await coordinator.textInstallSnapshot())
        speechReadiness = await coordinator.transcriptionReadiness()
        textReadiness = await coordinator.intelligenceReadiness()
        speakerModelsReady = await coordinator.speakerModelsInstalled()

        let queued = (try? await store.analysisJobs(state: .queued)) ?? []
        let failed = ((try? await store.analysisJobs(state: .failed)) ?? []).filter { $0.kind != .voiceScan }
        queuedJobs = queued.filter { $0.kind != .voiceScan }.count
        if scanInProgress || queued.contains(where: { $0.kind == .voiceScan }) { await refreshScan() }
        let running = (try? await store.analysisJobs(state: .running)) ?? []
        let pending = queued + running
        pendingTranscriptions = pending.filter { $0.kind == .transcription || $0.kind == .retranscription }.count
        replacingChunks = Set(pending.filter(\.isReplacement).compactMap(\.chunkID))
        pendingSummaries = pending.filter { $0.kind == .intelligence }.count
        failedReplacements = Set(failed.filter { $0.kind == .retranscription }.compactMap(\.chunkID))
        failedJobs = failed.count
        recentJobError = failed.sorted { $0.updatedAt > $1.updatedAt }.first?.lastError.map(FriendlyError.from(raw:))

        let sessions = (try? await store.sessions()) ?? []
        var allSessionIDs = Set(sessions.map(\.id))
        if let chunkSessions = try? await store.sessionIDsWithStoredChunks() {
            allSessionIDs.formUnion(chunkSessions)
        }
        sessionCount = allSessionIDs.count

        var chunksTotal = 0
        var groupsTotal = 0
        for sessionID in allSessionIDs {
            chunksTotal += await coordinator.receivedChunks(sessionID: sessionID).count
            groupsTotal += ((try? await store.conversationGroups(sessionID: sessionID)) ?? []).count
        }
        chunkCount = chunksTotal
        groupCount = groupsTotal
    }

    func installModels() {
        guard !isInstalling else { return }
        guard let coordinator else {
            lastError = Self.storageUnavailableMessage
            return
        }
        lastError = nil

        if allModelsReady {
            statusMessage = "Both models are already installed and ready."
            Task { await refresh() }
            return
        }

        isInstalling = true
        installStage = "Preparing model download…"
        statusMessage = "Starting model download…"

        Task { [weak self] in
            guard let self else { return }
            defer {
                self.isInstalling = false
                self.installStage = nil
            }
            do {
                if await coordinator.transcriptionReadiness() != .ready {
                    self.installStage = "Downloading speech model (1/3)…"
                    try await coordinator.installSpeechModel()
                }
                if await coordinator.intelligenceReadiness() != .ready {
                    self.installStage = "Downloading text model (2/3)…"
                    try await coordinator.installTextModel()
                }
                if !(await coordinator.speakerModelsInstalled()) {
                    self.installStage = "Downloading speaker model (3/3)…"
                    try await coordinator.installSpeakerModels()
                }
                // Jobs that failed pre-install (modelNotReady) become runnable.
                let retriedTranscription = await coordinator.requeueFailedJobs(kind: .transcription, triggerDrain: false)
                let retriedIntelligence = await coordinator.requeueFailedJobs(kind: .intelligence, triggerDrain: false)
                await self.refresh()
                if retriedTranscription + retriedIntelligence > 0 || self.queuedJobs > 0 || self.scanInProgress {
                    self.statusMessage = "Models installed. Processing your recordings…"
                    coordinator.kickProcessing()
                } else {
                    self.statusMessage = "Both models installed and verified."
                }
            } catch is CancellationError {
                self.statusMessage = "Download cancelled. Tap Install models to resume where it left off."
            } catch {
                self.lastError = "Model download failed. \(error.localizedDescription)"
                self.statusMessage = nil
            }
            await self.refresh()
        }
    }

    func cancelInstall() {
        guard isInstalling, let coordinator else { return }
        statusMessage = "Cancelling download…"
        Task { await coordinator.cancelModelInstalls() }
    }

    func processNow() {
        guard !isProcessing else { return }
        guard let coordinator else {
            lastError = Self.storageUnavailableMessage
            return
        }

        isProcessing = true
        lastError = nil
        recentJobError = nil
        statusMessage = "Checking for new recordings…"

        Task { [weak self] in
            guard let self else { return }
            defer { self.isProcessing = false }

            await coordinator.reconcilePendingTranscriptions()
            await self.refresh()

            let speech = await coordinator.transcriptionReadiness()
            let text = await coordinator.intelligenceReadiness()

            if speech != .ready {
                if self.chunkCount == 0 && self.queuedJobs == 0 && self.failedJobs == 0 {
                    self.statusMessage = "No recordings yet. Install the models over Wi-Fi when you're ready."
                } else {
                    self.statusMessage = "The speech model isn't ready yet (\(Self.readinessLabel(speech).lowercased())). Tap Install models first."
                }
                self.lastDrain = self.statusMessage ?? ""
                return
            }

            self.statusMessage = "Processing recordings…"
            let summary = await coordinator.runManualProcessing()
            await self.refresh()

            let message: String
            let totalWork = summary.transcriptionJobs + summary.regroupedSessions + summary.intelligenceJobs
            if totalWork > 0 {
                var parts: [String] = []
                if summary.transcriptionJobs > 0 {
                    parts.append("\(summary.transcriptionJobs) clip\(summary.transcriptionJobs == 1 ? "" : "s") transcribed")
                }
                if summary.regroupedSessions > 0 {
                    parts.append("\(summary.regroupedSessions) session\(summary.regroupedSessions == 1 ? "" : "s") grouped")
                }
                if summary.intelligenceJobs > 0 {
                    parts.append("\(summary.intelligenceJobs) \(summary.intelligenceJobs == 1 ? "summary" : "summaries") updated")
                }
                var combined = "Done: " + parts.joined(separator: ", ") + "."
                if text != .ready {
                    combined += " Install the text model to get titles and summaries."
                }
                if self.failedJobs > 0 {
                    combined += " \(self.failedJobs) \(self.failedJobs == 1 ? "item" : "items") couldn't be processed."
                }
                message = combined
            } else if self.failedJobs > 0 {
                message = "Nothing new was processed. \(self.failedJobs) \(self.failedJobs == 1 ? "item" : "items") couldn't be processed. See Problems below."
            } else if self.chunkCount == 0 {
                message = "No recordings to process yet."
            } else if text != .ready {
                message = "All clips are transcribed. Install the text model to get titles and summaries."
            } else {
                message = "Everything is up to date."
            }

            self.statusMessage = message
            self.lastDrain = message
        }
    }

    // MARK: - Phone-local capture controls

    func startPhoneRecording() {
        runPhoneCaptureAction { try await $0.startSession() }
    }

    func pausePhoneRecording() {
        runPhoneCaptureAction { try await $0.pauseSession() }
    }

    func resumePhoneRecording() {
        runPhoneCaptureAction { try await $0.resumeSession() }
    }

    func stopPhoneRecording() {
        runPhoneCaptureAction { try await $0.stopSession() }
    }

    func refreshPhoneCaptureState() async {
        microphonePermission = PhoneCaptureService.microphonePermission()
        guard let phoneCapture else { return }
        phoneSession = await phoneCapture.currentSession()
        await refreshPhoneCaptureCounts()
    }

    func refreshPhoneCaptureCounts() async {
        guard let phoneCapture, let id = phoneSession?.id else {
            phoneFinalizedCount = 0
            phoneArchivedCount = 0
            phonePendingIngestCount = 0
            return
        }
        phoneFinalizedCount = await phoneCapture.finalizedChunks(sessionID: id).count
        phonePendingIngestCount = await phoneCapture.pendingIngestCount(sessionID: id)
        if let coordinator {
            phoneArchivedCount = await coordinator.receivedChunks(sessionID: id).count
        }
    }

    private func runPhoneCaptureAction(
        _ action: @escaping (PhoneCaptureService) async throws -> RecordingSession
    ) {
        guard !phoneCaptureBusy else { return }
        guard let phoneCapture else {
            phoneCaptureError = "Recording isn't available right now. Restart the app and try again."
            return
        }
        phoneCaptureBusy = true
        phoneCaptureError = nil
        Task { [weak self] in
            guard let self else { return }
            defer { self.phoneCaptureBusy = false }
            do {
                let updated = try await action(phoneCapture)
                self.phoneSession = updated
                self.microphonePermission = PhoneCaptureService.microphonePermission()
                await self.refreshPhoneCaptureCounts()
                await self.refresh()
            } catch {
                self.microphonePermission = PhoneCaptureService.microphonePermission()
                self.phoneSession = await phoneCapture.currentSession()
                self.phoneCaptureError = Self.captureErrorMessage(for: error)
                await self.refreshPhoneCaptureCounts()
            }
        }
    }

    private static func captureErrorMessage(for error: Error) -> String {
        switch error as? RecorderError {
        case .microphoneDenied:
            return "Microphone access is off. Turn it on in Settings > Privacy & Security > Microphone."
        case .lowStorage:
            return "There isn't enough free storage on this \(DeviceNaming.current) to record. Free up some space and try again."
        case .notImplemented:
            return "Recording isn't supported on this device."
        case .storageFailure:
            return "Recording couldn't start because audio couldn't be saved. Try again."
        case .invalidState(let state):
            return "That isn't available while recording is \(state.displayName.lowercased())."
        case .some(let recorderError):
            return recorderError.localizedDescription
        case .none:
            return "Something went wrong with recording. Try again."
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            isForegroundActive = true
            Task { [weak self] in
                await self?.coordinator?.activate()
                await self?.phoneCapture?.appDidBecomeActive()
                await self?.refreshPhoneCaptureState()
                await self?.live.reloadFromArchive()
                await self?.refresh()
            }
        case .inactive:
            isForegroundActive = false
            refreshTask?.cancel()
            // Pause GPU/model drains on `.inactive` (screen lock / app switcher)
            // BEFORE iOS transitions the process to `.background`.
            Task { [weak self] in
                await self?.coordinator?.pauseForBackground()
                await self?.phoneCapture?.appWillResignActive()
            }
        case .background:
            isForegroundActive = false
            refreshTask?.cancel()
            Task { [weak self] in
                await self?.coordinator?.pauseForBackground()
                await self?.phoneCapture?.appDidEnterBackground()
            }
            #if os(iOS)
            bgScheduler?.schedule()
            #endif
            coordinator?.flushDeletionIntents()
        default:
            break
        }
    }

    #if DEBUG
    private func applyFixtureStatus() {
        // -NoTouchFixtureActivity speechFirst|speech|transcribing|organizing|summarizing
        switch UserDefaults.standard.string(forKey: "NoTouchFixtureActivity") {
        case "speechFirst":
            analysisActivity = AnalysisActivity(phase: .transcribing(current: 1, total: 1),
                preparing: .speech(firstOnThisDevice: true), preparingSince: Date().addingTimeInterval(-194))
        case "speech":
            analysisActivity = AnalysisActivity(phase: .transcribing(current: 1, total: 1),
                preparing: .speech(firstOnThisDevice: false), preparingSince: Date().addingTimeInterval(-3))
        case "transcribing":
            analysisActivity = AnalysisActivity(phase: .transcribing(current: 2, total: 5), preparing: .none, preparingSince: nil)
        case "organizing":
            analysisActivity = AnalysisActivity(phase: .organizing, preparing: .none, preparingSince: nil)
        case "summarizing":
            analysisActivity = AnalysisActivity(phase: .summarizing(current: 1, total: 3), preparing: .none, preparingSince: nil)
        default:
            break
        }
        speechReadiness = .ready
        textReadiness = .ready
        speakerModelsReady = !UserDefaults.standard.bool(forKey: "NoTouchFixtureNoSpeakerModels")
        if voiceScan == nil { voiceScan = UIFixtures.scanStatus }
        if UIFixtures.scanDemo == "missing" { speakerModelsReady = false }
        // -NoTouchFixturePending N: N clips to transcribe (plus 2 summaries).
        let pendingFixture = UserDefaults.standard.integer(forKey: "NoTouchFixturePending")
        pendingTranscriptions = pendingFixture
        pendingSummaries = pendingFixture > 0 ? 2 : 0
        queuedJobs = pendingTranscriptions + pendingSummaries
        sessionCount = 2
        chunkCount = 67
        groupCount = 3
        failedJobs = 0
        engineLabel = "Speech: WhisperKit (on-device) · Text: MLX (on-device)"
    }
    #endif

    static let storageUnavailableMessage = "No Touch couldn't open its storage. Restart the app and try again."

    /// Human name for an engine identifier such as `whisperkit` or `mlx-lm`.
    static func engineDisplayName(_ identifier: String) -> String {
        let id = identifier.lowercased()
        if id.contains("whisper") { return "WhisperKit (on-device)" }
        if id.contains("mlx") { return "MLX (on-device)" }
        if id.hasPrefix("vad") || id.hasPrefix("heuristic") { return "Basic (built-in)" }
        return identifier
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .capitalized
    }

    /// Re-queues every failed job and starts processing again.
    func retryFailedJobs() {
        guard let coordinator, !isRetryingFailedJobs else { return }
        isRetryingFailedJobs = true
        lastError = nil
        Task { [weak self] in
            let speech = await coordinator.requeueFailedJobs(kind: .transcription, triggerDrain: false)
            let text = await coordinator.requeueFailedJobs(kind: .intelligence, triggerDrain: false)
            let retried = speech + text
            await self?.refresh()
            if retried > 0 {
                coordinator.kickProcessing()
                self?.statusMessage = "Retrying \(retried) \(retried == 1 ? "item" : "items")…"
            }
            self?.isRetryingFailedJobs = false
        }
    }

    static func readinessLabel(_ state: ModelReadinessState) -> String {
        switch state {
        case .notInstalled: return "Not installed"
        case .downloading: return "Downloading…"
        case .verifying: return "Verifying…"
        case .ready: return "Ready"
        case .failed: return "Failed"
        }
    }
}

final class PhoneRecorderAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Synchronously initialize the shared runtime before launch finishes so
        // `BGTaskScheduler.shared.register` and `WCSession.default.delegate`
        // never assert or miss callbacks on headless background wakes.
        _ = PhoneRecorderModel.shared
        return true
    }
}

@main
struct PhoneRecorderApp: App {
    @UIApplicationDelegateAdaptor(PhoneRecorderAppDelegate.self) private var appDelegate
    @ObservedObject private var model = PhoneRecorderModel.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if UIFixtures.isEnabled, let demo = UIFixtures.scanDemo {
                NavigationStack {
                    if demo == "status" { ContentView(model: model) }
                    else { PeopleView() }
                }
            } else if UIFixtures.isEnabled, UserDefaults.standard.bool(forKey: "NoTouchVoiceDemo"),
               let recording = UIFixtures.cachedDays.flatMap(\.recordings).first(where: { $0.title == "Daily standup" }) {
                NavigationStack {
                    List { TranscriptSection(segments: recording.segments, origin: recording.startedAt) }
                        .readableContentWidth()
                        .navigationTitle(recording.displayTitle)
                        .toolbar { NavigationLink("People") { PeopleView() } }
                }
            } else {
                RootView(model: model, live: model.live)
            }
            #else
            RootView(model: model, live: model.live)
            #endif
        }
        .onChange(of: scenePhase) { _, phase in
            model.scenePhaseChanged(phase)
        }
    }
}
