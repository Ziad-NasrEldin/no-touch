import Foundation

#if os(iOS) && canImport(BackgroundTasks)
import BackgroundTasks
import os

/// iOS background drain of the durable analysis queue via `BGProcessingTask`.
///
/// This is the "transfers and analysis may be delayed by OS scheduling"
/// path the spec allows: the system decides when the task actually runs
/// (typically while charging, on Wi-Fi, or in maintenance windows), so this
/// supplements — never replaces — foreground draining on `.active`.
///
/// Honest bounds:
/// - `requiresExternalPower = false`, `requiresNetworkConnectivity = false`:
///   inference is on-device; the OS may still defer heavy work on battery.
/// - Each drain pass is bounded (`maxJobsPerKind`); the loop exits when a
///   pass runs nothing. Work left over reschedules a later OS window.
/// - Expiration cancels only the drain Task. Transcriptions requeue
///   immediately on unwind, or on archive reopen if iOS kills the process.
///   The runner's process-lifetime `cancelled` flag is deliberately NOT touched here — routine
///   OS expiration must not disable every later drain (foreground kick,
///   `activate()`, or another BG window). `SessionCoordinator.cancelProcessing`
///   remains for deliberate lifecycle shutdown only.
public final class BackgroundAnalysisScheduler: @unchecked Sendable {
    public static let taskIdentifier = "com.ziadahmed.WatchRecorder.processing"

    private let coordinator: SessionCoordinator

    public init(coordinator: SessionCoordinator) {
        self.coordinator = coordinator
    }

    /// Registers the launch handler. MUST be called during app launch —
    /// BGTaskScheduler asserts if registration happens after the app has
    /// finished launching.
    public func register() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.taskIdentifier,
            using: nil
        ) { [weak self] task in
            guard let task = task as? BGProcessingTask, let self else {
                task.setTaskCompleted(success: false)
                return
            }
            self.handle(task)
        }
    }

    /// Submits (or refreshes) the processing request. `earliestBeginDate`
    /// nil means "as soon as feasible" — the OS still decides. Call when
    /// entering the background, and after installs leave runnable work.
    public func schedule(earliestBeginDate: Date? = nil) {
        let request = BGProcessingTaskRequest(identifier: Self.taskIdentifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        request.earliestBeginDate = earliestBeginDate
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            Task {
                await coordinator.recordDiagnostic(
                    name: "integration.bg_schedule_failed",
                    payload: ["error": "\(type(of: error))"]
                )
            }
        }
    }

    private func handle(_ task: BGProcessingTask) {
        // `setTaskCompleted` is documented callable from any thread; BGTask
        // is not Sendable so box it for the `sending` Task closure.
        // An atomic once-guard ensures `expirationHandler` can immediately
        // satisfy iOS's short expiration deadline without waiting for an
        // in-flight CoreML/WhisperKit call (5–30 s) to unwind, preventing
        // RunningBoard watchdog kills while never calling `setTaskCompleted`
        // twice.
        let boxed = UncheckedSendableBox(task)
        let completionLock = OSAllocatedUnfairLock(initialState: false)
        let completeOnce: @Sendable (Bool) -> Void = { success in
            let shouldComplete = completionLock.withLock { alreadyCompleted -> Bool in
                if alreadyCompleted { return false }
                alreadyCompleted = true
                return true
            }
            if shouldComplete {
                boxed.value.setTaskCompleted(success: success)
            }
        }

        let drain = Task(priority: .background) { [weak self] in
            guard let self else {
                completeOnce(false)
                return
            }
            // Keep each background pass small and bounded so memory and CPU
            // stay well inside iOS's background task budget; `processAnalysisQueue`
            // unloads WhisperKit immediately when backgrounded.
            let summary = await coordinator.processAnalysisQueue(maxJobsPerKind: 4)
            let ran = summary.transcriptionJobs + summary.intelligenceJobs
            let remaining = await coordinator.queuedJobCount()
            completeOnce(!Task.isCancelled)
            if remaining > 0 || (Task.isCancelled && ran > 0) {
                // Work remains — ask the OS for another window.
                self.schedule(earliestBeginDate: Date().addingTimeInterval(15 * 60))
            }
        }
        task.expirationHandler = { [weak self] in
            // Cancel the drain cooperatively AND report completion immediately
            // so RunningBoard never kills the process waiting for WhisperKit.
            drain.cancel()
            if let coordinator = self?.coordinator {
                Task { await coordinator.recordDiagnostic(name: "integration.bg_expired", payload: [:]) }
            }
            completeOnce(false)
            self?.schedule(earliestBeginDate: Date().addingTimeInterval(15 * 60))
        }
    }
}

/// Sendable box for values that are thread-safe but lack `Sendable`
/// conformance — `BGTask` callbacks are documented thread-safe.
private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
#endif
