import PhoneAI
import SwiftUI
import UIKit
import AVFoundation
import RecorderContracts
import PhoneIntegration
import PhoneStorage

// MARK: - Model

/// One continuous recording. The watch saves audio in 1-minute clips;
/// back-to-back clips of the same session are merged into one item here.
struct RecordingItem: Identifiable {
    let id: UUID
    let sessionID: UUID
    /// Clip IDs in playback order.
    let chunkIDs: [UUID]
    let startedAt: Date
    let endedAt: Date
    let duration: TimeInterval
    let speechSeconds: TimeInterval?
    let transcript: String?
    let segments: [TranscriptSegment]
    /// Summary/title/category of the conversation this clip belongs to.
    let title: String?
    let summary: String?
    let category: String?

    var displayTitle: String {
        title ?? startedAt.formatted(date: .omitted, time: .shortened)
    }
}

/// A conversation the phone grouped out of one or more recordings.
struct ConversationItem: Identifiable {
    let id: UUID
    let startedAt: Date?
    let endedAt: Date?
    let title: String?
    let summary: String?
    let category: String?
    let isProvisional: Bool
    let transcript: String
    let segments: [TranscriptSegment]
    let chunkIDs: [UUID]
    let duration: TimeInterval

    var displayTitle: String {
        title ?? "Conversation"
    }
}

struct DaySection: Identifiable {
    let id: Date          // start of day
    var recordings: [RecordingItem]
    var conversations: [ConversationItem]

    var totalDuration: TimeInterval { recordings.reduce(0) { $0 + $1.duration } }
}

@MainActor
final class RecordingsLibrary: ObservableObject {
    @Published private(set) var days: [DaySection] = []
    @Published private(set) var isLoading = false

    private nonisolated(unsafe) var loadTask: Task<Void, Never>?

    deinit {
        loadTask?.cancel()
    }

    func recording(id: UUID) -> RecordingItem? {
        for day in days {
            if let match = day.recordings.first(where: { $0.id == id }) {
                return match
            }
        }
        return nil
    }

    func conversation(id: UUID) -> ConversationItem? {
        for day in days {
            if let match = day.conversations.first(where: { $0.id == id }) {
                return match
            }
        }
        return nil
    }

    /// Debounced, coalesced reload triggered by live notification bursts;
    /// cancels any previous in-flight load before starting a fresh one.
    func scheduleLoad(from coordinator: SessionCoordinator?, debounceMilliseconds: UInt64 = 150) {
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            if debounceMilliseconds > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMilliseconds))
            }
            guard !Task.isCancelled else { return }
            await self?.performLoad(from: coordinator)
        }
    }

    func load(from coordinator: SessionCoordinator?) async {
        loadTask?.cancel()
        let task = Task<Void, Never> { @MainActor [weak self] in
            await self?.performLoad(from: coordinator)
        }
        loadTask = task
        await task.value
    }

    private func performLoad(from coordinator: SessionCoordinator?) async {
        guard let coordinator, !Task.isCancelled else { return }
        isLoading = true
        defer { isLoading = false }
        // Run SQLite reads + dictionary assembly off `@MainActor` so large
        // archives never stall the UI or trip main-thread watchdogs.
        var loaded = await Self.buildDays(from: coordinator)
        guard !Task.isCancelled else { return }
        #if DEBUG
        if UIFixtures.isEnabled {
            let realDayIDs = Set(loaded.map(\.id))
            loaded += UIFixtures.cachedDays.filter { !realDayIDs.contains($0.id) }
            loaded.sort { $0.id > $1.id }
        }
        #endif
        days = loaded
    }

    private nonisolated static func buildDays(from coordinator: SessionCoordinator) async -> [DaySection] {
        let store = coordinator.archiveStore()
        let calendar = Calendar.current

        var sessionIDs = Set((try? await store.sessionIDsWithStoredChunks()) ?? [])
        for session in (try? await store.sessions()) ?? [] { sessionIDs.insert(session.id) }
        guard !Task.isCancelled else { return [] }

        var byDay: [Date: DaySection] = [:]
        for sessionID in sessionIDs {
            guard !Task.isCancelled else { return [] }
            let chunks = await coordinator.receivedChunks(sessionID: sessionID)
            let chunkByID = Dictionary(chunks.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            let segments = (try? await store.transcriptSegments(sessionID: sessionID)) ?? []
            let textByChunk = Dictionary(grouping: segments, by: \.chunkID)
                .mapValues { $0.sorted { $0.startTime < $1.startTime }.map(\.text).joined(separator: " ") }

            let groups = (try? await store.conversationGroups(sessionID: sessionID)) ?? []
            var metaByGroup: [UUID: GeneratedConversationMetadata] = [:]
            var groupBySegment: [UUID: UUID] = [:]
            for group in groups {
                if let meta = try? await store.effectiveMetadata(conversationID: group.id) {
                    metaByGroup[group.id] = meta
                }
                for segID in group.segmentIDs { groupBySegment[segID] = group.id }
            }
            let segmentsByChunk = Dictionary(grouping: segments, by: \.chunkID)
                .mapValues { $0.sorted { $0.startTime < $1.startTime } }

            // Merge back-to-back clips (gap ≤ 15 s) into one recording.
            let ordered = chunks.sorted {
                if $0.integrity.wallStartedAt == $1.integrity.wallStartedAt {
                    return $0.integrity.sequenceNumber < $1.integrity.sequenceNumber
                }
                return $0.integrity.wallStartedAt < $1.integrity.wallStartedAt
            }
            var runs: [[AudioChunkMetadata]] = []
            for chunk in ordered {
                if let last = runs.last?.last,
                   chunk.integrity.wallStartedAt.timeIntervalSince(last.integrity.wallEndedAt) <= 15 {
                    runs[runs.count - 1].append(chunk)
                } else {
                    runs.append([chunk])
                }
            }

            for run in runs {
                guard let first = run.first, let last = run.last else { continue }
                let runSegments = run.flatMap { segmentsByChunk[$0.id] ?? [] }
                let owningGroup = Dictionary(grouping: runSegments.compactMap { groupBySegment[$0.id] }, by: { $0 })
                    .max(by: { $0.value.count < $1.value.count })?.key
                let meta = owningGroup.flatMap { metaByGroup[$0] }
                let start = first.integrity.wallStartedAt
                let day = calendar.startOfDay(for: start)
                let text = run.compactMap { textByChunk[$0.id] }
                    .joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let duration = run.reduce(0.0) { total, chunk in
                    // Older clips were sealed with a 0 s duration; fall back
                    // to their wall-clock span.
                    let d = chunk.integrity.duration
                    return total + (d > 0 ? d : max(0, chunk.integrity.wallEndedAt.timeIntervalSince(chunk.integrity.wallStartedAt)))
                }
                let speech = run.compactMap { $0.integrity.voiceActivity?.speechSeconds }
                let item = RecordingItem(
                    id: first.id,
                    sessionID: sessionID,
                    chunkIDs: run.map(\.id),
                    startedAt: start,
                    endedAt: last.integrity.wallEndedAt,
                    duration: duration,
                    speechSeconds: speech.isEmpty ? nil : speech.reduce(0, +),
                    transcript: text.isEmpty ? nil : text,
                    segments: runSegments,
                    title: meta?.title,
                    summary: meta?.summary,
                    category: meta?.suggestedCategory
                )
                byDay[day, default: DaySection(id: day, recordings: [], conversations: [])].recordings.append(item)
            }

            let segmentByID = Dictionary(segments.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            for group in groups {
                let meta = metaByGroup[group.id]
                let groupSegments = group.segmentIDs.compactMap { segmentByID[$0] }
                let anchor = group.startedAt ?? groupSegments.compactMap(\.wallStartTime).min()
                guard let anchor else { continue }
                let day = calendar.startOfDay(for: anchor)
                var seenChunkIDs = Set<UUID>()
                var orderedChunkIDs: [UUID] = []
                for seg in groupSegments where seenChunkIDs.insert(seg.chunkID).inserted {
                    orderedChunkIDs.append(seg.chunkID)
                }
                let groupDuration = orderedChunkIDs.reduce(0.0) { total, cid in
                    guard let chunk = chunkByID[cid] else { return total }
                    let d = chunk.integrity.duration
                    return total + (d > 0 ? d : max(0, chunk.integrity.wallEndedAt.timeIntervalSince(chunk.integrity.wallStartedAt)))
                }
                let item = ConversationItem(
                    id: group.id,
                    startedAt: anchor,
                    endedAt: group.endedAt,
                    title: meta?.title,
                    summary: meta?.summary,
                    category: meta?.suggestedCategory,
                    isProvisional: group.isProvisional,
                    transcript: groupSegments.map(\.text).joined(separator: " "),
                    segments: groupSegments,
                    chunkIDs: orderedChunkIDs,
                    duration: groupDuration
                )
                byDay[day, default: DaySection(id: day, recordings: [], conversations: [])].conversations.append(item)
            }
        }

        return byDay.values
            .map { section in
                var s = section
                s.recordings.sort { $0.startedAt > $1.startedAt }
                s.conversations.sort { ($0.startedAt ?? .distantPast) > ($1.startedAt ?? .distantPast) }
                return s
            }
            .sorted { $0.id > $1.id }
    }
}

// MARK: - Playback

/// High-frequency playback clock isolated from `ChunkPlayer` so 5 Hz time
/// updates only invalidate `MiniPlayerBar` and the playback scrubber — never
/// the full `RecordingsView` list or detail views.
@MainActor
final class PlaybackProgress: ObservableObject {
    @Published var currentTime: TimeInterval = 0
}

@MainActor
final class ChunkPlayer: ObservableObject {
    enum PlaybackState: Equatable {
        case idle
        case loading
        case playing
        case paused
    }

    let progress = PlaybackProgress()

    @Published private(set) var activeID: UUID?
    @Published private(set) var state: PlaybackState = .idle
    @Published private(set) var activeTitle: String = ""
    @Published private(set) var totalDuration: TimeInterval = 0
    @Published private(set) var currentClipIndex: Int = 0
    @Published private(set) var clipCount: Int = 0
    @Published private(set) var errorMessage: String?

    var currentTime: TimeInterval { progress.currentTime }
    var playingID: UUID? { state == .playing ? activeID : nil }

    func isActive(_ id: UUID) -> Bool { activeID == id && state != .idle }
    func isPlaying(_ id: UUID) -> Bool { activeID == id && state == .playing }
    func isPaused(_ id: UUID) -> Bool { activeID == id && state == .paused }
    func isLoading(_ id: UUID) -> Bool { activeID == id && state == .loading }

    private var loadGeneration: UInt64 = 0
    private nonisolated(unsafe) var player: AVQueuePlayer?
    private var clipURLs: [URL] = []
    private var clipDurations: [TimeInterval] = []
    private var clipStartOffsets: [TimeInterval] = []
    private var itemIndexByID: [ObjectIdentifier: Int] = [:]
    private var nextEnqueuedClipIndex: Int = 0
    /// Keep only a small rolling window of `AVPlayerItem`s alive in
    /// `AVQueuePlayer` so hours-long recordings (hundreds of 1-min clips)
    /// never exhaust iOS's per-process file-descriptor limit (EMFILE).
    private static let maxBufferedItems = 3
    private nonisolated(unsafe) var timeObserver: Any?
    private nonisolated(unsafe) var currentItemKVO: NSKeyValueObservation?
    private nonisolated(unsafe) var itemStatusKVO: NSKeyValueObservation?
    private nonisolated(unsafe) var timeControlKVO: NSKeyValueObservation?
    private nonisolated(unsafe) var notificationObservers: [NSObjectProtocol] = []
    private var isScrubbing = false
    /// Returns true when local iPhone capture owns the audio session, so
    /// playback refuses to clobber `.record` instead of interrupting capture.
    var isPhoneRecordingProvider: (() -> Bool)?

    deinit {
        currentItemKVO?.invalidate()
        itemStatusKVO?.invalidate()
        timeControlKVO?.invalidate()
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        nonisolated(unsafe) let p = player
        nonisolated(unsafe) let obs = timeObserver
        let cleanup: @Sendable () -> Void = {
            if let p, let obs {
                p.removeTimeObserver(obs)
            }
            p?.pause()
            p?.removeAllItems()
        }
        if Thread.isMainThread {
            cleanup()
        } else {
            DispatchQueue.main.async(execute: cleanup)
        }
    }

    func togglePlayPause(for item: RecordingItem, coordinator: SessionCoordinator?) async {
        await togglePlayPause(
            id: item.id,
            title: item.displayTitle,
            chunkIDs: item.chunkIDs,
            fallbackDuration: item.duration,
            coordinator: coordinator
        )
    }

    func togglePlayPause(for item: ConversationItem, coordinator: SessionCoordinator?) async {
        await togglePlayPause(
            id: item.id,
            title: item.displayTitle,
            chunkIDs: item.chunkIDs,
            fallbackDuration: item.duration,
            coordinator: coordinator
        )
    }

    func togglePlayPause(
        id: UUID,
        title: String,
        chunkIDs: [UUID],
        fallbackDuration: TimeInterval,
        coordinator: SessionCoordinator?
    ) async {
        errorMessage = nil

        if activeID == id {
            switch state {
            case .playing:
                pause()
                return
            case .paused:
                resume()
                return
            case .loading:
                stop()
                return
            case .idle:
                break
            }
        }

        stop(clearError: true, deactivateSession: false)
        loadGeneration &+= 1
        let generation = loadGeneration

        activeID = id
        activeTitle = title
        state = .loading
        progress.currentTime = 0
        totalDuration = max(0, fallbackDuration)
        currentClipIndex = 0
        clipCount = chunkIDs.count

        guard let coordinator else {
            fail("Your recordings couldn't be opened. Restart the app and try again.")
            return
        }
        guard !chunkIDs.isEmpty else {
            fail("There is no audio for this item.")
            return
        }

        let store = coordinator.archiveStore()
        var urls: [URL] = []
        let fm = FileManager.default
        for chunkID in chunkIDs {
            if let url = try? await store.audioFileURL(chunkID: chunkID),
               let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber,
               size.intValue > 0 {
                urls.append(url)
            }
        }

        guard generation == loadGeneration else { return }
        guard !urls.isEmpty else {
            fail("The audio for this recording is no longer available. It may have been deleted or is empty.")
            return
        }

        // Probe real clip durations asynchronously so scrubbing and total length are exact.
        var durations: [TimeInterval] = []
        durations.reserveCapacity(urls.count)
        let perClipFallback = fallbackDuration > 0 ? fallbackDuration / Double(urls.count) : 0
        for url in urls {
            let asset = AVURLAsset(url: url)
            let loaded = try? await asset.load(.duration)
            let seconds = loaded.map(CMTimeGetSeconds) ?? .nan
            if seconds.isFinite && seconds > 0 {
                durations.append(seconds)
            } else {
                durations.append(perClipFallback)
            }
        }

        guard generation == loadGeneration else { return }

        if isPhoneRecordingProvider?() == true {
            fail("Pause recording on this \(DeviceNaming.current) to play audio.")
            return
        }

        do {
            try configureAudioSessionForPlayback()
        } catch {
            fail("Playback couldn't start. Try again.")
            return
        }

        var offsets: [TimeInterval] = []
        offsets.reserveCapacity(durations.count)
        var running: TimeInterval = 0
        for d in durations {
            offsets.append(running)
            running += d
        }

        clipURLs = urls
        clipDurations = durations
        clipStartOffsets = offsets
        clipCount = urls.count
        totalDuration = running > 0 ? running : max(0, fallbackDuration)
        currentClipIndex = 0
        progress.currentTime = 0

        buildQueue(startingAt: 0, localOffset: 0, autoPlay: true)
    }

    func toggleCurrentPlayPause() {
        switch state {
        case .playing: pause()
        case .paused: resume()
        case .loading: stop()
        case .idle: break
        }
    }

    func pause() {
        guard state == .playing else { return }
        player?.pause()
        state = .paused
    }

    func resume() {
        guard state == .paused, let player else { return }
        errorMessage = nil
        if isPhoneRecordingProvider?() == true {
            errorMessage = "Pause recording on this \(DeviceNaming.current) to play audio."
            return
        }
        do {
            try configureAudioSessionForPlayback()
        } catch {
            fail("Playback couldn't resume. Try again.")
            return
        }
        player.play()
        state = .playing
    }

    func beginScrubbing() {
        isScrubbing = true
    }

    func scrub(to seconds: TimeInterval) {
        progress.currentTime = min(max(0, seconds), totalDuration)
    }

    func endScrubbing(at seconds: TimeInterval) {
        isScrubbing = false
        seek(to: seconds)
    }

    func skip(by delta: TimeInterval) {
        guard state == .playing || state == .paused else { return }
        seek(to: currentTime + delta)
    }

    func seek(to target: TimeInterval) {
        guard !clipURLs.isEmpty, state == .playing || state == .paused else { return }
        let clamped = min(max(0, target), max(totalDuration, 0))
        let wasPlaying = (state == .playing)

        // Find the clip containing `clamped`.
        var targetIndex = clipURLs.count - 1
        for i in clipURLs.indices {
            let start = clipStartOffsets[i]
            let end = start + clipDurations[i]
            if clamped < end || i == clipURLs.count - 1 {
                targetIndex = i
                break
            }
        }
        let localOffset = max(0, clamped - clipStartOffsets[targetIndex])
        progress.currentTime = clamped

        if targetIndex == currentClipIndex, let player, player.currentItem != nil {
            let cm = CMTime(seconds: localOffset, preferredTimescale: 600)
            player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
        } else {
            buildQueue(startingAt: targetIndex, localOffset: localOffset, autoPlay: wasPlaying)
        }
    }

    func clearError() {
        errorMessage = nil
    }

    func stop(clearError: Bool = true, deactivateSession: Bool = true) {
        loadGeneration &+= 1
        tearDownPlayer()
        activeID = nil
        activeTitle = ""
        state = .idle
        progress.currentTime = 0
        totalDuration = 0
        currentClipIndex = 0
        clipCount = 0
        clipURLs = []
        clipDurations = []
        clipStartOffsets = []
        isScrubbing = false
        if clearError { errorMessage = nil }
        releaseAudioSessionIfAppropriate(deactivateSession: deactivateSession)
    }

    // MARK: - Internals

    private func fail(_ message: String) {
        tearDownPlayer()
        activeID = nil
        activeTitle = ""
        state = .idle
        progress.currentTime = 0
        totalDuration = 0
        currentClipIndex = 0
        clipCount = 0
        clipURLs = []
        clipDurations = []
        clipStartOffsets = []
        isScrubbing = false
        errorMessage = message
        releaseAudioSessionIfAppropriate(deactivateSession: true)
    }

    private func releaseAudioSessionIfAppropriate(deactivateSession: Bool) {
        if BackgroundKeepAlive.shared.isActive {
            BackgroundKeepAlive.shared.resumeIfNeeded()
        } else if deactivateSession, isPhoneRecordingProvider?() != true {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func configureAudioSessionForPlayback() throws {
        let session = AVAudioSession.sharedInstance()
        // Keep `.mixWithOthers` whenever BackgroundKeepAlive's silent audio
        // engine is running so playback never conflicts with or stalls it.
        if BackgroundKeepAlive.shared.isActive {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        } else {
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
        }
        try session.setActive(true)
    }

    private func tearDownPlayer() {
        if let player, let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        currentItemKVO?.invalidate()
        currentItemKVO = nil
        itemStatusKVO?.invalidate()
        itemStatusKVO = nil
        timeControlKVO?.invalidate()
        timeControlKVO = nil
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        notificationObservers = []
        itemIndexByID = [:]
        nextEnqueuedClipIndex = 0
        player?.pause()
        player?.removeAllItems()
        player = nil
    }

    private func buildQueue(startingAt startIndex: Int, localOffset: TimeInterval, autoPlay: Bool) {
        tearDownPlayer()
        guard startIndex >= 0, startIndex < clipURLs.count else {
            stop(clearError: false)
            return
        }

        let initialEnd = min(startIndex + Self.maxBufferedItems, clipURLs.count)
        var items: [AVPlayerItem] = []
        var indexMap: [ObjectIdentifier: Int] = [:]
        for idx in startIndex..<initialEnd {
            let item = AVPlayerItem(url: clipURLs[idx])
            items.append(item)
            indexMap[ObjectIdentifier(item)] = idx
        }
        itemIndexByID = indexMap
        nextEnqueuedClipIndex = initialEnd

        let queuePlayer = AVQueuePlayer(items: items)
        queuePlayer.automaticallyWaitsToMinimizeStalling = false
        self.player = queuePlayer
        self.currentClipIndex = startIndex

        if localOffset > 0 {
            let cm = CMTime(seconds: localOffset, preferredTimescale: 600)
            queuePlayer.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
        }

        currentItemKVO = queuePlayer.observe(\.currentItem, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.syncCurrentItem()
            }
        }

        timeControlKVO = queuePlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.syncTimeControlStatus()
            }
        }

        let center = NotificationCenter.default
        notificationObservers.append(center.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
        ) { [weak self] note in
            let itemID = note.object.map { ObjectIdentifier($0 as AnyObject) }
            Task { @MainActor [weak self] in
                self?.handleItemEnded(itemID: itemID)
            }
        })

        notificationObservers.append(center.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: nil, queue: .main
        ) { [weak self] note in
            let itemID = note.object.map { ObjectIdentifier($0 as AnyObject) }
            let reason = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            Task { @MainActor [weak self] in
                self?.handleItemFailed(itemID: itemID, reason: reason)
            }
        })

        notificationObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                if rawType == AVAudioSession.InterruptionType.began.rawValue {
                    self?.pause()
                }
            }
        })

        timeObserver = queuePlayer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.2, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            let seconds = CMTimeGetSeconds(time)
            Task { @MainActor [weak self] in
                self?.handlePeriodicTime(seconds)
            }
        }

        if autoPlay {
            queuePlayer.play()
            state = .playing
        } else {
            state = .paused
        }
    }

    private func refillQueueWindow() {
        guard let player else { return }
        while player.items().count < Self.maxBufferedItems, nextEnqueuedClipIndex < clipURLs.count {
            let idx = nextEnqueuedClipIndex
            let item = AVPlayerItem(url: clipURLs[idx])
            itemIndexByID[ObjectIdentifier(item)] = idx
            player.insert(item, after: nil)
            nextEnqueuedClipIndex += 1
        }
    }

    private func syncCurrentItem() {
        itemStatusKVO?.invalidate()
        itemStatusKVO = nil
        guard let item = player?.currentItem else { return }
        if let idx = itemIndexByID[ObjectIdentifier(item)] {
            currentClipIndex = idx
        }
        refillQueueWindow()
        itemStatusKVO = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.syncCurrentItemStatus()
            }
        }
    }

    private func syncCurrentItemStatus() {
        guard let item = player?.currentItem else { return }
        if item.status == .failed {
            let reason = item.error?.localizedDescription ?? "Unplayable audio clip."
            handleItemFailed(itemID: ObjectIdentifier(item), reason: reason)
        }
    }

    private func syncTimeControlStatus() {
        guard let player, state != .idle else { return }
        switch player.timeControlStatus {
        case .playing:
            state = .playing
        case .paused:
            if state == .playing { state = .paused }
        case .waitingToPlayAtSpecifiedRate:
            break
        @unknown default:
            break
        }
    }

    private func handlePeriodicTime(_ localSeconds: Double) {
        guard !isScrubbing, state != .idle, localSeconds.isFinite else { return }
        let base = currentClipIndex < clipStartOffsets.count ? clipStartOffsets[currentClipIndex] : 0
        progress.currentTime = min(max(0, base + max(0, localSeconds)), max(totalDuration, base + max(0, localSeconds)))
    }

    private func handleItemEnded(itemID: ObjectIdentifier?) {
        guard let itemID, let idx = itemIndexByID.removeValue(forKey: itemID) else { return }
        if idx >= clipURLs.count - 1 {
            stop(clearError: false)
        } else {
            refillQueueWindow()
        }
    }

    private func handleItemFailed(itemID: ObjectIdentifier?, reason: String?) {
        guard let itemID, let idx = itemIndexByID[itemID] else { return }
        let message = "Part \(idx + 1) of this recording couldn't be played and was skipped."
        let nextIndex = idx + 1
        if nextIndex < clipURLs.count {
            errorMessage = message
            buildQueue(startingAt: nextIndex, localOffset: 0, autoPlay: state == .playing)
        } else {
            fail("The last part of this recording couldn't be played.")
        }
    }
}

// MARK: - Views

/// A recording or conversation the library can show in detail.
enum LibraryRoute: Hashable {
    case recording(UUID)
    case conversation(UUID)
}

struct RecordingsView: View {
    @ObservedObject var model: PhoneRecorderModel
    @ObservedObject var live: LiveRecordingStatus
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @StateObject private var library = RecordingsLibrary()
    @StateObject private var player = ChunkPlayer()
    /// Detail shown beside the list in the iPad split view.
    @State private var selection: LibraryRoute?
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    private var isRegular: Bool { sizeClass == .regular }

    var body: some View {
        Group {
            if isRegular {
                // iPad / wide windows: list and detail side by side.
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    List(selection: $selection) {
                        libraryContent
                    }
                    .navigationTitle("Recordings")
                    .refreshable { await reload() }
                    .toolbar(removing: .sidebarToggle)
                    .navigationSplitViewColumnWidth(min: 320, ideal: 380, max: 480)
                } detail: {
                    NavigationStack {
                        detail(for: selection)
                    }
                    .id(selection)
                }
                .navigationSplitViewStyle(.balanced)
            } else {
                NavigationStack {
                    List {
                        libraryContent
                    }
                    .navigationTitle("Recordings")
                    .refreshable { await reload() }
                    .navigationDestination(for: LibraryRoute.self) { route in
                        detail(for: route)
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if player.state != .idle {
                MiniPlayerBar(player: player, progress: player.progress, isFloating: isRegular)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: RecorderLiveNotifications.chunkDidArrive)) { _ in
            if scenePhase == .active {
                library.scheduleLoad(from: model.coordinator)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: RecorderLiveNotifications.analysisDidChange)) { _ in
            if scenePhase == .active {
                library.scheduleLoad(from: model.coordinator)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                library.scheduleLoad(from: model.coordinator, debounceMilliseconds: 0)
            }
        }
        .onChange(of: model.isPhoneRecording) { _, recording in
            if recording && player.state != .idle {
                player.stop(clearError: true, deactivateSession: false)
            }
        }
        .onChange(of: library.days.isEmpty) { _, _ in
            selectFirstIfNeeded()
        }
        .onChange(of: sizeClass) { _, _ in
            selectFirstIfNeeded()
        }
        .task {
            player.isPhoneRecordingProvider = { [weak model] in model?.isPhoneRecording ?? false }
            await reload()
            selectFirstIfNeeded()
        }
    }

    /// In the split view, open the newest item instead of an empty pane.
    private func selectFirstIfNeeded() {
        guard isRegular, selection == nil, let day = library.days.first else { return }
        if let convo = day.conversations.first {
            selection = .conversation(convo.id)
        } else if let rec = day.recordings.first {
            selection = .recording(rec.id)
        }
    }

    @ViewBuilder
    private var libraryContent: some View {
        if live.isLive {
            Section {
                LiveRecordingBanner(status: live)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }
        }

        if let error = player.errorMessage {
            Section {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.primary)
                    Spacer()
                    Button {
                        player.clearError()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .hoverEffect(.highlight)
                    .accessibilityLabel("Dismiss playback error")
                }
                .padding(.vertical, 2)
            }
        }

        if library.days.isEmpty {
            ContentUnavailableView {
                Label(library.isLoading ? "Loading…" : "No recordings yet",
                      systemImage: "waveform")
            } description: {
                Text(DeviceNaming.isPad
                     ? "Tap Start day in the Record tab. Recordings appear here as clips are saved."
                     : "Tap Start day on your Apple Watch or in the Record tab. Recordings appear here as clips are saved.")
            }
            .listRowBackground(Color.clear)
        }

        ForEach(library.days) { day in
            Section {
                ForEach(day.conversations) { convo in
                    conversationRow(convo)
                }
                ForEach(day.recordings) { rec in
                    recordingRow(rec)
                }
            } header: {
                HStack {
                    Text(Self.dayTitle(day.id))
                    Spacer()
                    Text("\(day.recordings.count) \(day.recordings.count == 1 ? "recording" : "recordings") · \(Self.duration(day.totalDuration))")
                        .textCase(nil)
                }
            }
        }
    }

    @ViewBuilder
    private func conversationRow(_ convo: ConversationItem) -> some View {
        let route = LibraryRoute.conversation(convo.id)
        Group {
            if isRegular {
                ConversationRow(item: convo, isSelected: selection == route)
                    .tag(route)
            } else {
                NavigationLink(value: route) {
                    ConversationRow(item: convo)
                }
            }
        }
        .contextMenu {
            if !convo.chunkIDs.isEmpty {
                Button {
                    Task { await player.togglePlayPause(for: convo, coordinator: model.coordinator) }
                } label: {
                    if player.isPlaying(convo.id) {
                        Label("Pause", systemImage: "pause")
                    } else {
                        Label("Play", systemImage: "play")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func recordingRow(_ rec: RecordingItem) -> some View {
        let route = LibraryRoute.recording(rec.id)
        HStack(spacing: 12) {
            Button {
                Task { await player.togglePlayPause(for: rec, coordinator: model.coordinator) }
            } label: {
                Group {
                    if player.isLoading(rec.id) {
                        ProgressView()
                    } else {
                        Image(systemName: player.isPlaying(rec.id) ? "pause.circle.fill" : "play.circle.fill")
                            .font(.title2)
                            .foregroundStyle(isRegular && selection == route ? AnyShapeStyle(.white) : AnyShapeStyle(.tint))
                    }
                }
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .hoverEffect(.highlight)
            .accessibilityLabel(player.isPlaying(rec.id) ? "Pause \(rec.displayTitle)" : "Play \(rec.displayTitle)")

            if isRegular {
                RecordingRowContent(
                    item: rec,
                    isActive: player.isActive(rec.id),
                    isPlaying: player.isPlaying(rec.id),
                    isSelected: selection == route
                )
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                NavigationLink(value: route) {
                    RecordingRowContent(
                        item: rec,
                        isActive: player.isActive(rec.id),
                        isPlaying: player.isPlaying(rec.id)
                    )
                }
            }
        }
        .padding(.vertical, 2)
        .tag(route)
        .contextMenu {
            Button {
                Task { await player.togglePlayPause(for: rec, coordinator: model.coordinator) }
            } label: {
                if player.isPlaying(rec.id) {
                    Label("Pause", systemImage: "pause")
                } else {
                    Label("Play", systemImage: "play")
                }
            }
        }
    }

    @ViewBuilder
    private func detail(for route: LibraryRoute?) -> some View {
        switch route {
        case .recording(let id):
            if let item = library.recording(id: id) {
                RecordingDetailView(recordingID: id, fallbackItem: item, library: library, model: model, player: player)
            } else {
                emptyDetail
            }
        case .conversation(let id):
            if let item = library.conversation(id: id) {
                ConversationDetailView(conversationID: id, fallbackItem: item, library: library, model: model, player: player)
            } else {
                emptyDetail
            }
        case nil:
            emptyDetail
        }
    }

    private var emptyDetail: some View {
        ContentUnavailableView {
            Label(library.days.isEmpty ? "No recordings yet" : "Select a recording", systemImage: "waveform")
        } description: {
            Text(library.days.isEmpty
                 ? "Start your day in the Record tab. Recordings and conversations appear here."
                 : "Choose a conversation or recording to see its summary, audio, and transcript.")
        }
    }

    private func reload() async {
        await model.refresh()
        await library.load(from: model.coordinator)
    }

    static func dayTitle(_ day: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(day) { return "Today" }
        if cal.isDateInYesterday(day) { return "Yesterday" }
        if cal.isDate(day, equalTo: Date(), toGranularity: .year) {
            return day.formatted(.dateTime.weekday(.wide).day().month(.wide))
        }
        return day.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).year())
    }

    @MainActor
    private static let shortDurationFormatter: DateComponentsFormatter = {
        let f = DateComponentsFormatter()
        f.allowedUnits = [.minute, .second]
        f.unitsStyle = .abbreviated
        return f
    }()

    @MainActor
    private static let longDurationFormatter: DateComponentsFormatter = {
        let f = DateComponentsFormatter()
        f.allowedUnits = [.hour, .minute]
        f.unitsStyle = .abbreviated
        return f
    }()

    @MainActor
    static func duration(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds)
        if clamped < 1 { return "0s" }
        let f = clamped >= 3600 ? longDurationFormatter : shortDurationFormatter
        return f.string(from: clamped) ?? "\(Int(clamped))s"
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }
}

private struct MiniPlayerBar: View {
    @ObservedObject var player: ChunkPlayer
    @ObservedObject var progress: PlaybackProgress
    /// iPad: a floating, width-limited player card instead of a full-width bar.
    var isFloating = false

    var body: some View {
        if isFloating {
            controls
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(maxWidth: 560)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(.separator.opacity(0.6), lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
                .padding(.horizontal, 24)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity)
        } else {
            VStack(spacing: 0) {
                Divider()
                controls
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial)
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Button {
                player.toggleCurrentPlayPause()
            } label: {
                Group {
                    if player.state == .loading {
                        ProgressView()
                    } else {
                        Image(systemName: player.state == .playing ? "pause.fill" : "play.fill")
                            .font(.title3)
                    }
                }
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .hoverEffect(.highlight)
            .accessibilityLabel(player.state == .playing ? "Pause playback" : "Resume playback")

            VStack(alignment: .leading, spacing: 2) {
                Text(player.activeTitle)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    Text("\(RecordingsView.clock(progress.currentTime)) / \(RecordingsView.clock(player.totalDuration))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if player.clipCount > 1 {
                        Text("· Clip \(player.currentClipIndex + 1)/\(player.clipCount)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()

            if isFloating, player.totalDuration > 0 {
                ProgressView(value: min(progress.currentTime, player.totalDuration), total: player.totalDuration)
                    .frame(width: 140)
                    .accessibilityHidden(true)
            }

            Button {
                player.stop()
            } label: {
                Image(systemName: "stop.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .hoverEffect(.highlight)
            .keyboardShortcut(".", modifiers: .command)
            .accessibilityLabel("Stop playback")
        }
    }
}

private struct RecordingRowContent: View {
    let item: RecordingItem
    let isActive: Bool
    let isPlaying: Bool
    var isSelected = false
    /// `.increased` only while drawn on the accent-colored selection; an unfocused
    /// (grey) selection stays `.standard`, so colors must not be forced white there.
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(item.displayTitle)
                    .font(.headline)
                    .lineLimit(1)
                Text("· \(RecordingsView.duration(item.duration))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if isPlaying {
                    Image(systemName: "waveform")
                        .font(.caption)
                        .foregroundStyle(isSelected && prominence == .increased ? AnyShapeStyle(.white) : AnyShapeStyle(.tint))
                        .symbolEffect(.variableColor.iterative, isActive: true)
                } else if isActive {
                    Text("Paused")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            Text(item.transcript ?? "Not transcribed yet")
                .font(.subheadline)
                .foregroundStyle(item.transcript == nil ? .tertiary : .secondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .naturalTextDirection(for: item.transcript ?? "")
        }
    }
}

private struct ConversationRow: View {
    let item: ConversationItem
    /// Selected in the iPad split view (drawn on the accent highlight).
    var isSelected = false

    @Environment(\.backgroundProminence) private var prominence
    /// True only on the accent-colored highlight; a grey (unfocused) selection keeps normal colors.
    private var isProminent: Bool { isSelected && prominence == .increased }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .foregroundStyle(isProminent ? AnyShapeStyle(.white) : AnyShapeStyle(.purple))
                Text(item.displayTitle).font(.headline)
                Spacer()
                if let start = item.startedAt {
                    Text(start.formatted(date: .omitted, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let category = item.category {
                Text(category)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 2)
                    .background(isProminent ? AnyShapeStyle(.white.opacity(0.25)) : AnyShapeStyle(.purple.opacity(0.15)), in: Capsule())
            }
            Text(item.summary ?? item.transcript)
                .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .naturalTextDirection(for: item.summary ?? item.transcript)
        }
        .padding(.vertical, 2)
    }
}

private struct PlaybackScrubberView: View {
    let isThisItem: Bool
    let displayedTotal: TimeInterval
    let clipCount: Int
    let currentClipIndex: Int
    let player: ChunkPlayer
    @ObservedObject var progress: PlaybackProgress

    private var displayedCurrent: TimeInterval { isThisItem ? progress.currentTime : 0 }

    var body: some View {
        VStack(spacing: 4) {
            Slider(
                value: Binding(
                    get: { min(displayedCurrent, displayedTotal) },
                    set: { newVal in
                        if isThisItem {
                            player.scrub(to: newVal)
                        }
                    }
                ),
                in: 0...max(displayedTotal, 0.1),
                onEditingChanged: { editing in
                    guard isThisItem else { return }
                    if editing {
                        player.beginScrubbing()
                    } else {
                        player.endScrubbing(at: progress.currentTime)
                    }
                }
            )
            .disabled(!isThisItem)

            HStack {
                Text(RecordingsView.clock(displayedCurrent))
                Spacer()
                if isThisItem && clipCount > 1 {
                    Text("Clip \(currentClipIndex + 1) of \(clipCount)")
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                Text(RecordingsView.clock(displayedTotal))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }
}

private struct AudioPlaybackSection: View {
    let itemID: UUID
    let title: String
    /// AI title only (nil when untitled) — used to name the shared file.
    let shareTitle: String?
    let startedAt: Date?
    let chunkIDs: [UUID]
    let duration: TimeInterval
    @ObservedObject var model: PhoneRecorderModel
    @ObservedObject var player: ChunkPlayer

    private var isThisItem: Bool { player.isActive(itemID) }
    private var displayedTotal: TimeInterval { isThisItem && player.totalDuration > 0 ? player.totalDuration : max(0, duration) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if displayedTotal > 0 {
                PlaybackScrubberView(
                    isThisItem: isThisItem,
                    displayedTotal: displayedTotal,
                    clipCount: player.clipCount,
                    currentClipIndex: player.currentClipIndex,
                    player: player,
                    progress: player.progress
                )
            }

            HStack(spacing: 12) {
                Button {
                    Task {
                        await player.togglePlayPause(
                            id: itemID,
                            title: title,
                            chunkIDs: chunkIDs,
                            fallbackDuration: duration,
                            coordinator: model.coordinator
                        )
                    }
                } label: {
                    HStack(spacing: 6) {
                        if player.isLoading(itemID) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Loading…")
                        } else if player.isPlaying(itemID) {
                            Image(systemName: "pause.fill")
                            Text("Pause")
                        } else if player.isPaused(itemID) {
                            Image(systemName: "play.fill")
                            Text("Resume")
                        } else {
                            Image(systemName: "play.fill")
                            Text("Play recording")
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.space, modifiers: [])

                ShareRecordingButton(
                    title: shareTitle,
                    startedAt: startedAt,
                    chunkIDs: chunkIDs,
                    model: model
                )

                if isThisItem {
                    Button {
                        player.skip(by: -15)
                    } label: {
                        Image(systemName: "gobackward.15")
                    }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.leftArrow, modifiers: .command)
                    .accessibilityLabel("Rewind 15 seconds")

                    Button {
                        player.skip(by: 15)
                    } label: {
                        Image(systemName: "goforward.15")
                    }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.rightArrow, modifiers: .command)
                    .accessibilityLabel("Forward 15 seconds")

                    Button(role: .destructive) {
                        player.stop()
                    } label: {
                        Image(systemName: "stop.fill")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Stop playback")
                }
            }

            if let error = player.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct RecordingDetailView: View {
    let recordingID: UUID
    let fallbackItem: RecordingItem
    @ObservedObject var library: RecordingsLibrary
    @ObservedObject var model: PhoneRecorderModel
    @ObservedObject var player: ChunkPlayer

    @State private var submitting = false
    @State private var requestError: String?

    private var item: RecordingItem {
        library.recording(id: recordingID) ?? fallbackItem
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    if let category = item.category { CategoryChip(text: category) }
                    Text(item.summary ?? (item.transcript == nil
                        ? (model.speechReadiness == .ready
                            ? "No summary yet. Tap Process now to transcribe and summarize this recording."
                            : "No summary yet. Install the models on the Status tab, then tap Process now.")
                        : "No summary yet. It appears once the text model has processed this conversation."))
                        .foregroundStyle(item.summary == nil ? .secondary : .primary)
                }
                .padding(.vertical, 4)

                if item.transcript == nil || item.summary == nil {
                    ProcessNowButton(model: model, showsAllProcessed: false)

                    if !model.isProcessing, !model.analysisActivity.isActive,
                       let status = model.statusMessage, !status.isEmpty {
                        Text(status)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                let pending = submitting || !model.replacingChunks.isDisjoint(with: item.chunkIDs)
                Button {
                    submitting = true
                    requestError = nil
                    Task {
                        defer { submitting = false }
                        do {
                            guard let coordinator = model.coordinator else { throw RecorderError.storageFailure }
                            try await coordinator.retranscribe(chunkIDs: item.chunkIDs)
                            await model.refresh()
                        } catch {
                            requestError = "Couldn’t queue this recording. Check that the audio is still available."
                        }
                    }
                } label: {
                    Label(pending ? "Re-transcription queued" : "Re-transcribe", systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(pending || !model.speakerModelsReady || model.speechReadiness != .ready)
                if let requestError {
                    Text(requestError).font(.footnote).foregroundStyle(.red)
                } else if !pending && !model.failedReplacements.isDisjoint(with: item.chunkIDs) {
                    Text("Some clips couldn’t be re-transcribed. Their previous transcripts are unchanged.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if !model.speakerModelsReady || model.speechReadiness != .ready {
                    Text("Install speech and speaker models in Status to re-transcribe.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } header: { Text("Summary") }

            Section("Audio") {
                AudioPlaybackSection(
                    itemID: item.id,
                    title: item.displayTitle,
                    shareTitle: item.title,
                    startedAt: item.startedAt,
                    chunkIDs: item.chunkIDs,
                    duration: item.duration,
                    model: model,
                    player: player
                )
                LabeledContent("Time", value: "\(item.startedAt.formatted(date: .abbreviated, time: .shortened)) – \(item.endedAt.formatted(date: .omitted, time: .shortened))")
                LabeledContent("Length", value: RecordingsView.duration(item.duration))
                if item.chunkIDs.count > 1 {
                    LabeledContent("Clips", value: "\(item.chunkIDs.count)")
                }
                if let speech = item.speechSeconds {
                    LabeledContent("Speech detected", value: RecordingsView.duration(speech))
                }
            }

            TranscriptSection(segments: item.segments, origin: item.startedAt)
        }
        .readableContentWidth()
        .navigationTitle(item.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ConversationDetailView: View {
    let conversationID: UUID
    let fallbackItem: ConversationItem
    @ObservedObject var library: RecordingsLibrary
    @ObservedObject var model: PhoneRecorderModel
    @ObservedObject var player: ChunkPlayer

    private var item: ConversationItem {
        library.conversation(id: conversationID) ?? fallbackItem
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    if let category = item.category { CategoryChip(text: category) }
                    Text(item.summary ?? "No summary yet.")
                        .foregroundStyle(item.summary == nil ? .secondary : .primary)
                }
                .padding(.vertical, 4)
            } header: { Text("Summary") }

            Section("Audio") {
                if !item.chunkIDs.isEmpty {
                    AudioPlaybackSection(
                        itemID: item.id,
                        title: item.displayTitle,
                        shareTitle: item.title,
                        startedAt: item.startedAt,
                        chunkIDs: item.chunkIDs,
                        duration: item.duration,
                        model: model,
                        player: player
                    )
                }
                if let start = item.startedAt {
                    LabeledContent("Started", value: start.formatted(date: .abbreviated, time: .shortened))
                }
                if let end = item.endedAt {
                    LabeledContent("Ended", value: end.formatted(date: .omitted, time: .shortened))
                }
            }

            TranscriptSection(segments: item.segments, origin: item.startedAt)
        }
        .readableContentWidth()
        .navigationTitle(item.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct CategoryChip: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(.purple.opacity(0.15), in: Capsule())
    }
}

/// Transcript rendered as speaker turns: consecutive segments from the same
/// speaker (within the same clip) merge into one block.
struct TranscriptSection: View {
    @ObservedObject private var voices = VoiceDirectory.shared
    @State private var matches = [VoiceKey: VoiceMatch]()
    @State private var selected: VoiceKey?
    private var chunks: Set<UUID> { Set(segments.map(\.chunkID)) }
    let segments: [TranscriptSegment]
    let origin: Date?

    static let palette: [Color] = [.blue, .orange, .green, .pink, .teal, .indigo, .brown]

    var body: some View {
        let turns = TranscriptPresentation.turns(segments)
        let numbers = TranscriptPresentation.identities(segments, matches: matches)
        let speakerCount = Set(numbers.values).count
        Section {
            if let failure = voices.failure { Text(failure).foregroundStyle(.red) }
            if turns.isEmpty {
                Text("Not transcribed yet.").foregroundStyle(.secondary)
            } else {
                ForEach(turns) { turn in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            if let key = turn.key, let index = numbers[key] {
                                Button { selected = key } label: {
                                    HStack(spacing: 6) {
                                        Circle().frame(width: 8, height: 8)
                                        Text(label(key, index))
                                        Image(systemName: "chevron.down").font(.caption2)
                                    }
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(color(index))
                                    .frame(minHeight: 32).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            } else { Text("Speaker").font(.caption).foregroundStyle(.secondary) }
                            Spacer()
                            if let time = turn.time {
                                Text(time.formatted(date: .omitted, time: .standard))
                                    .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                        Text(turn.text)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .naturalTextDirection(for: turn.text)
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            Text(speakerCount > 1 ? "Transcript · \(speakerCount) speakers" : "Transcript")
        }
        .task(id: segments.map(\.id)) {
            await voices.refresh()
            matches = await voices.matches(chunks)
        }
        .onReceive(voices.$people) { _ in Task { matches = await voices.matches(chunks) } }
        .sheet(item: $selected) { key in VoicePicker(key: key, match: matches[key]) }
    }

    private func label(_ key: VoiceKey, _ index: Int) -> String {
        guard let match = matches[key], let person = voices.people.first(where: { $0.id == match.person })
        else { return "Speaker \(index + 1)" }
        return match.suggested ? "\(person.name)? \(match.score)%" : person.name
    }

    private func color(_ id: Int?) -> Color {
        guard let id else { return .secondary }
        return Self.palette[abs(id) % Self.palette.count]
    }
}

// MARK: - Sharing

/// Stitches a recording's 1-minute clips into one `.m4a` in a temp folder so
/// it can be handed to the system share sheet as a single file.
enum RecordingExporter {
    enum ExportError: LocalizedError {
        case archiveUnavailable
        case noAudio
        case exportFailed(String)

        var errorDescription: String? {
            switch self {
            case .archiveUnavailable: return "Your recordings couldn't be opened. Restart the app and try again."
            case .noAudio: return "The audio for this recording is no longer available. It may have been deleted or is empty."
            case .exportFailed: return "The audio couldn't be prepared for sharing. Try again."
            }
        }
    }

    static var exportRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("SharedRecordings", isDirectory: true)
    }

    /// Removes files from previous shares; called before each new export.
    static func purgeOldExports() {
        try? FileManager.default.removeItem(at: exportRoot)
    }

    static func fileName(title: String?, startedAt: Date?) -> String {
        var base = "No Touch"
        if let startedAt {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd HH.mm"
            base += " \(f.string(from: startedAt))"
        }
        let cleanedTitle = (title ?? "")
            .components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>\n\r"))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanedTitle.isEmpty {
            base += " - \(String(cleanedTitle.prefix(60)))"
        }
        return base + ".m4a"
    }

    static func export(
        chunkIDs: [UUID],
        title: String?,
        startedAt: Date?,
        coordinator: SessionCoordinator?
    ) async throws -> URL {
        guard let coordinator else { throw ExportError.archiveUnavailable }
        purgeOldExports()
        let folder = exportRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = folder.appendingPathComponent(fileName(title: title, startedAt: startedAt))
        try await writeAudio(chunkIDs: chunkIDs, to: output, coordinator: coordinator)
        return output
    }

    /// Maximum clips stitched in one `AVMutableComposition` pass so multi-hour
    /// exports (hundreds of 1-min clips) never exceed iOS's ~256 FD limit.
    private static let stitchBatchSize = 48

    /// Writes the given clips as one `.m4a` at `output` (single clips are
    /// copied as-is; multiple clips are stitched in bounded batches).
    static func writeAudio(
        chunkIDs: [UUID],
        to output: URL,
        coordinator: SessionCoordinator
    ) async throws {
        let store = coordinator.archiveStore()
        let fm = FileManager.default

        var sources: [URL] = []
        for chunkID in chunkIDs {
            if let url = try? await store.audioFileURL(chunkID: chunkID),
               let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
               size.intValue > 0 {
                sources.append(url)
            }
        }
        guard !sources.isEmpty else { throw ExportError.noAudio }

        try await stitchBatched(sources: sources, to: output)
    }

    private static func stitchBatched(sources: [URL], to output: URL) async throws {
        let fm = FileManager.default
        if sources.count == 1 {
            try fm.copyItem(at: sources[0], to: output)
            return
        }
        if sources.count <= stitchBatchSize {
            try await stitchSinglePass(sources: sources, to: output)
            return
        }

        let stagingDir = fm.temporaryDirectory
            .appendingPathComponent("NoTouchStitch-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        var current = sources
        var round = 0
        while current.count > stitchBatchSize {
            var nextRound: [URL] = []
            var offset = 0
            var batchIndex = 0
            while offset < current.count {
                try Task.checkCancellation()
                let end = min(offset + stitchBatchSize, current.count)
                let slice = Array(current[offset..<end])
                if slice.count == 1 {
                    nextRound.append(slice[0])
                } else {
                    let batchURL = stagingDir.appendingPathComponent("r\(round)-b\(batchIndex).m4a")
                    do {
                        try await stitchSinglePass(sources: slice, to: batchURL)
                        nextRound.append(batchURL)
                    } catch ExportError.noAudio {
                        // All clips in this slice were unreadable; skip cleanly.
                    }
                }
                offset = end
                batchIndex += 1
            }
            guard !nextRound.isEmpty else { throw ExportError.noAudio }
            current = nextRound
            round += 1
        }
        if current.count == 1 {
            try fm.copyItem(at: current[0], to: output)
        } else {
            try await stitchSinglePass(sources: current, to: output)
        }
    }

    private static func stitchSinglePass(sources: [URL], to output: URL) async throws {
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw ExportError.exportFailed("Could not create audio track")
        }
        var cursor = CMTime.zero
        for url in sources {
            try Task.checkCancellation()
            let asset = AVURLAsset(url: url)
            // Skip unreadable clips rather than failing the whole share.
            guard let sourceTrack = try? await asset.loadTracks(withMediaType: .audio).first,
                  let range = try? await sourceTrack.load(.timeRange),
                  range.duration.seconds > 0 else { continue }
            try track.insertTimeRange(range, of: sourceTrack, at: cursor)
            cursor = cursor + range.duration
        }
        guard cursor.seconds > 0 else { throw ExportError.noAudio }

        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw ExportError.exportFailed("Export session unavailable")
        }
        if #available(iOS 18.0, *) {
            try await session.export(to: output, as: .m4a)
        } else {
            session.outputURL = output
            session.outputFileType = .m4a
            nonisolated(unsafe) let unsafeSession = session
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                unsafeSession.exportAsynchronously { continuation.resume() }
            }
            if unsafeSession.status != .completed {
                throw ExportError.exportFailed(unsafeSession.error?.localizedDescription ?? "unknown error")
            }
        }
    }
}

struct ShareableFile: Identifiable {
    let id = UUID()
    let url: URL
}

/// `UIActivityViewController` bridge — ShareLink needs the file up front,
/// but the merged audio is only produced when the user taps Share.
struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct ShareRecordingButton: View {
    let title: String?
    let startedAt: Date?
    let chunkIDs: [UUID]
    @ObservedObject var model: PhoneRecorderModel

    @State private var isExporting = false
    @State private var shareFile: ShareableFile?
    @State private var errorMessage: String?

    var body: some View {
        Button {
            Task { await share() }
        } label: {
            if isExporting {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: "square.and.arrow.up")
            }
        }
        .buttonStyle(.bordered)
        .disabled(isExporting || chunkIDs.isEmpty)
        .accessibilityLabel("Share recording")
        .accessibilityIdentifier("shareRecordingButton")
        .sheet(item: $shareFile) { file in
            ActivityShareSheet(items: [file.url])
                .presentationDetents([.medium, .large])
                .ignoresSafeArea()
        }
        .alert(
            "Couldn't share recording",
            isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func share() async {
        isExporting = true
        defer { isExporting = false }
        do {
            let url = try await RecordingExporter.export(
                chunkIDs: chunkIDs,
                title: title,
                startedAt: startedAt,
                coordinator: model.coordinator
            )
            shareFile = ShareableFile(url: url)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
