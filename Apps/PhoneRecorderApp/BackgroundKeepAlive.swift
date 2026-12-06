#if DEBUG
import AVFoundation
import os

/// Keeps the iPhone app running in the background while the watch is
/// recording, so clips are transcribed the moment they arrive instead of
/// waiting for iOS to grant a background task.
///
/// How: an `AVAudioEngine` plays silence through a `.playback` session that
/// mixes with other audio (music, calls and other apps are unaffected), which
/// together with the `audio` background mode stops iOS suspending the app.
/// Use only in local debug builds. Release builds use background tasks.
@MainActor
final class BackgroundKeepAlive {
    static let shared = BackgroundKeepAlive()

    private var engine = AVAudioEngine()
    private var player = AVAudioPlayerNode()
    private var buffer: AVAudioPCMBuffer?
    private var observers: [NSObjectProtocol] = []
    private var graphNeedsRebuild = false
    private(set) var isActive = false

    private nonisolated static let runningLock = OSAllocatedUnfairLock(initialState: false)

    /// Thread-safe status readable from any isolation (the coordinator's drain policy asks).
    nonisolated static var isRunning: Bool {
        runningLock.withLock { $0 }
    }

    private init() {
        configureAudioGraph()
        let center = NotificationCenter.default
        // Calls, Siri or another app taking audio stop the engine; restart after.
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard raw == AVAudioSession.InterruptionType.ended.rawValue else { return }
            Task { @MainActor in self?.restartIfNeeded() }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleMediaServicesReset() }
        })
        observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleEngineConfigurationChange() }
        })
    }

    func start() {
        guard !isActive else { return }
        isActive = true
        Self.runningLock.withLock { $0 = true }
        restartIfNeeded()
    }

    func stop(deactivateSession: Bool = true) {
        guard isActive else { return }
        isActive = false
        Self.runningLock.withLock { $0 = false }
        player.stop()
        engine.stop()
        if deactivateSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    /// Re-engages the silent keep-alive engine if watch capture is still live
    /// (e.g., after local recording playback stops or an audio interruption ends).
    func resumeIfNeeded() {
        restartIfNeeded()
    }

    private func configureAudioGraph() {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1) else {
            buffer = nil
            return
        }
        engine = AVAudioEngine()
        player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0
        let frames = AVAudioFrameCount(format.sampleRate) // 1 s of silence
        if let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) {
            silence.frameLength = frames // zero-filled
            buffer = silence
        }
        graphNeedsRebuild = false
    }

    private func handleMediaServicesReset() {
        player.stop()
        engine.stop()
        configureAudioGraph()
        restartIfNeeded()
    }

    /// Audio route changes (AirPods, Bluetooth, car audio) invalidate
    /// `AVAudioEngine`'s internal graph. Rebuilding before restarting avoids
    /// uncatchable Objective-C `NSException`s from `engine.start()` / `player.play()`.
    private func handleEngineConfigurationChange() {
        player.stop()
        engine.stop()
        graphNeedsRebuild = true
        if isActive {
            configureAudioGraph()
            restartIfNeeded()
        }
    }

    private func restartIfNeeded() {
        guard isActive else { return }
        if graphNeedsRebuild || buffer == nil {
            configureAudioGraph()
        }
        guard let buffer else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            if !engine.isRunning {
                engine.prepare()
                try engine.start()
            }
            guard engine.isRunning else { return }
            if !player.isPlaying {
                player.scheduleBuffer(buffer, at: nil, options: .loops)
                player.play()
            }
        } catch {
            graphNeedsRebuild = true
            // Retried on the next interruption-ended / state change.
        }
    }
}
#else
/// Release builds never start a silent audio session to extend runtime.
@MainActor
final class BackgroundKeepAlive {
    static let shared = BackgroundKeepAlive()
    nonisolated static var isRunning: Bool { false }
    var isActive: Bool { false }

    private init() {}

    func start() {}
    func stop(deactivateSession: Bool = true) {}
    func resumeIfNeeded() {}
}
#endif
