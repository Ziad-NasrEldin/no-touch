import Foundation
import RecorderContracts

#if canImport(WhisperKit)
import WhisperKit
#if canImport(SpeakerKit)
import SpeakerKit
#endif

/// Real speech engine backed by Argmax WhisperKit (CoreML Whisper builds).
///
/// Compiled only when the `WhisperKit` product is registered on this target —
/// see handoff for the exact SPM registration I1 must apply. Hard rules this
/// engine keeps: `task: .transcribe` (never `.translate`), multilingual
/// variants only (the catalog never lists `.en` variants), per-window
/// language auto-detection (`detectLanguage: true`, `language: nil`), and
/// `wordTimestamps` so `LanguageSpanDeriver` can recover ar/en switching.
public actor WhisperKitSpeechEngine: SpeechTranscriptionEngine {
    public let engineIdentifier = "whisperkit"
    public let modelVersion: String
    public let requiresModelInstall = true

    private let variant: String
    private let descriptorID: String
    private var pipe: WhisperKit?
    private var speechInstallDirectory: URL?
    #if canImport(SpeakerKit)
    private var speakerKit: SpeakerKit?
    #endif

    public init(descriptor: ModelDescriptor) {
        guard case .whisperKitRepository(let variant, _) = descriptor.installMethod else {
            preconditionFailure("WhisperKitSpeechEngine requires a whisperKitRepository descriptor")
        }
        precondition(
            descriptor.isMultilingualArabicCapable,
            "WhisperKitSpeechEngine requires an Arabic-capable multilingual descriptor (English-only variants are forbidden)"
        )
        self.variant = variant
        self.descriptorID = descriptor.id
        self.modelVersion = descriptor.modelVersion
    }

    public func load(installedAt directory: URL?) async throws {
        if pipe != nil { return }
        guard let directory else {
            throw RecorderError.modelNotReady
        }
        // download: false — inference is fully offline after the install flow
        // delivered the variant folder; this engine must never hit the network.
        let config = WhisperKitConfig(
            model: variant,
            modelFolder: directory.path,
            // Neural Engine + CPU only: iOS forbids GPU work from background
            // apps, and the ANE is both fast and allowed while backgrounded,
            // so clips transcribe live as they arrive from the watch.
            computeOptions: ModelComputeOptions(
                melCompute: .cpuAndNeuralEngine,
                audioEncoderCompute: .cpuAndNeuralEngine,
                textDecoderCompute: .cpuAndNeuralEngine
            ),
            verbose: false,
            logLevel: .error,
            load: true,
            download: false
        )
        pipe = try await WhisperKit(config)
        // Speaker models live next to the speech model install.
        speechInstallDirectory = directory
    }

    public func unload() async {
        if let pipe {
            await pipe.unloadModels()
        }
        pipe = nil
        #if canImport(SpeakerKit)
        if let speakerKit { await speakerKit.unloadModels() }
        speakerKit = nil
        #endif
    }

    public func transcribe(
        samples: [Float],
        sampleRate: Int,
        mediaTimeOffset: TimeInterval
    ) async throws -> EngineTranscriptionResult {
        try Task.checkCancellation()
        guard sampleRate == 16_000, !samples.isEmpty else {
            return EngineTranscriptionResult(detectedLanguage: nil, segments: [])
        }
        var output = try await decode(samples, sampleRate: sampleRate, mediaTimeOffset: mediaTimeOffset)
        output.diarization = await assignSpeakers(
            to: &output.segments, samples: samples, mediaTimeOffset: mediaTimeOffset
        )
        #if canImport(SpeakerKit)
        // Release the per-clip model even when inference failed or expired.
        if let speakerKit { await speakerKit.unloadModels() }
        speakerKit = nil
        #endif
        try Task.checkCancellation()
        return output
    }

    private func decode(
        _ samples: [Float], sampleRate: Int, mediaTimeOffset: TimeInterval
    ) async throws -> EngineTranscriptionResult {
        guard let pipe else {
            throw RecorderError.modelNotReady
        }

        // WhisperKit's batched .vad path logs and discards failed windows.
        // Decode them serially so the job can retry instead of persisting a
        // partial success. Keep even a short final window on the clip clock.
        let windows = try await VADAudioChunker(windowPadding: 0).chunkAll(
            audioArray: samples, maxChunkLength: 30 * sampleRate, decodeOptions: nil
        )
        var engineSegments: [EngineTranscriptSegment] = []
        var detectedCount: [String: Int] = [:]
        for window in windows {
            try Task.checkCancellation()
            let offset = mediaTimeOffset + Double(window.seekOffsetIndex) / Double(sampleRate)
            let options = DecodingOptions(
                task: .transcribe,
                language: nil,
                temperatureFallbackCount: 0,
                detectLanguage: true,
                wordTimestamps: true,
                windowClipTime: min(1, Float(window.audioSamples.count) / Float(sampleRate * 2)),
                concurrentWorkerCount: 1
            )
            let results = try await pipe.transcribe(audioArray: window.audioSamples, decodeOptions: options)
            try Task.checkCancellation()
            for result in results {
                if !result.language.isEmpty {
                    detectedCount[result.language, default: 0] += result.segments.count
                }
                for segment in result.segments {
                    let text = Self.stripSpecialTokens(segment.text)
                    guard TranscriptSegment.hasVisibleText(text) else { continue }
                    let words = segment.words?.map {
                        EngineWord(
                            text: $0.word,
                            start: TimeInterval($0.start) + offset,
                            end: TimeInterval($0.end) + offset,
                            probability: Double($0.probability)
                        )
                    }
                    engineSegments.append(EngineTranscriptSegment(
                        start: TimeInterval(segment.start) + offset,
                        end: TimeInterval(segment.end) + offset,
                        text: text,
                        averageLogProbability: Double(segment.avgLogprob),
                        noSpeechProbability: Double(segment.noSpeechProb),
                        words: words
                    ))
                }
            }
        }
        let detected = detectedCount.max(by: { $0.value < $1.value })?.key
        engineSegments.sort { $0.start < $1.start }
        return EngineTranscriptionResult(detectedLanguage: detected, segments: engineSegments)
    }

    /// Diarizes the same audio with SpeakerKit (pyannote, on-device) and
    /// labels the transcript by speaker. Whisper often returns two people's
    /// back-to-back lines as one segment, so segments with word timestamps
    /// are split wherever the speaker changes.
    /// Best effort: any failure leaves segments unlabeled instead of failing
    /// the transcription.
    private func assignSpeakers(
        to segments: inout [EngineTranscriptSegment],
        samples: [Float],
        mediaTimeOffset: TimeInterval
    ) async -> EngineTranscriptionResult.Diarization {
        #if canImport(SpeakerKit)
        guard let speechDirectory = speechInstallDirectory,
              SpeakerModels.isInstalled(forSpeechInstall: speechDirectory)
        else { return .missingModels }
        do {
            if speakerKit == nil {
                try Task.checkCancellation()
                let config = PyannoteConfig(
                    downloadBase: SpeakerModels.directory(forSpeechInstall: speechDirectory).path,
                    download: false,
                    load: true,
                    verbose: false,
                    logLevel: .error,
                    fullRedundancy: false,
                    concurrentSegmenterWorkers: 1,
                    concurrentEmbedderWorkers: 1
                )
                // Keep the loader's config separate from the wrapper to avoid
                // a config -> diarizer -> loader -> config retain cycle.
                let diarizer = SpeakerKitDiarizer.pyannote(
                    config: config,
                    segmenterModelInfo: .segmenter(computeUnits: .cpuOnly),
                    embedderModelInfo: .embedder(computeUnits: .cpuAndNeuralEngine),
                    pldaModelInfo: .init(version: "pyannote-v4", variant: "W32A32",
                                         name: "speaker_clusterer", computeUnits: .cpuOnly)
                )
                speakerKit = try await SpeakerKit(SpeakerKitConfig(
                    download: false, verbose: false, logLevel: .error, load: true, diarizer: diarizer
                ))
            }
            try Task.checkCancellation()
            guard let speakerKit else { return .loadFailed }
            var result = try await speakerKit.diarize(audioArray: samples)
            // A change of language or pronunciation can fragment one voice.
            // Only reconsider singleton clusters. Never collapse a two-person
            // exchange or override the model with a prescribed speaker count.
            let counts = result.segments.compactMap { $0.speaker.speakerId }
                .reduce(into: [Int: Int]()) { $0[$1, default: 0] += 1 }
            if counts.count > 2, counts.values.contains(1) {
                try Task.checkCancellation()
                let options = PyannoteDiarizationOptions(clusterDistanceThreshold: 0.63)
                if let alternative = try? await speakerKit.diarize(audioArray: samples, options: options),
                   Self.onlyJoinsSimilarSingleton(result, alternative, counts: counts) {
                    result = alternative
                }
            }
            let turns: [SpeakerTurn] = result.segments.compactMap { turn in
                guard let id = turn.speaker.speakerId else { return nil }
                return SpeakerTurn(
                    id: id,
                    start: TimeInterval(turn.startTime) + mediaTimeOffset,
                    end: TimeInterval(turn.endTime) + mediaTimeOffset
                )
            }
            guard !turns.isEmpty else { return .noTurns }
            // Whisper can end immediately after the initial timestamp. Retry
            // once at the first detected speech onset, retaining the context
            // of subsequent turns and the original clip clock. If still empty,
            // the per-turn recovery below gets its usual independent pass.
            if segments.isEmpty, let onset = turns.map(\.start).min() {
                let start = Int((onset - mediaTimeOffset) * 16_000)
                if start > 0, start < samples.count {
                    try Task.checkCancellation()
                    if let retry = try? await decode(Array(samples[start...]), sampleRate: 16_000,
                                                    mediaTimeOffset: mediaTimeOffset + Double(start) / 16_000) {
                        segments = retry.segments
                    }
                }
            }
            segments = Self.splitBySpeaker(segments, turns: turns)
            // A mixed-language window can omit an entire reply. SpeakerKit
            // independently heard it, so give that span its own language
            // detection pass. Never overwrite speech we already decoded.
            var recoveryFailed = false
            for turn in turns where turn.end - turn.start >= 1 {
                guard !segments.contains(where: {
                    min($0.end, turn.end) - max($0.start, turn.start) > 0.15
                }) else { continue }
                try Task.checkCancellation()
                let start = max(0, Int((turn.start - mediaTimeOffset - 0.15) * 16_000))
                let end = min(samples.count, Int((turn.end - mediaTimeOffset + 0.15) * 16_000))
                guard start < end else { continue }
                guard let recovered = try? await decode(
                    Array(samples[start..<end]), sampleRate: 16_000,
                    mediaTimeOffset: mediaTimeOffset + Double(start) / 16_000
                ), !recovered.segments.isEmpty else {
                    recoveryFailed = true
                    continue
                }
                for var segment in recovered.segments {
                    segment.speakerID = turn.id
                    segments.append(segment)
                }
            }
            segments.sort { $0.start < $1.start }
            for index in segments.indices {
                if let id = segments[index].speakerID {
                    segments[index].speakerEmbedding = result.speakerCentroidEmbeddings[id]
                }
            }
            return recoveryFailed ? .recoveryFailed : .completed
        } catch {
            return speakerKit == nil ? .loadFailed : .inferenceFailed
        }
        #else
        return .unavailable
        #endif
    }

    #if canImport(SpeakerKit)
    // A smaller cluster count alone is insufficient. Require the same turn
    // boundaries and unchanged identities apart from a single close pair.
    private static func onlyJoinsSimilarSingleton(
        _ original: DiarizationResult, _ retry: DiarizationResult, counts: [Int: Int]
    ) -> Bool {
        guard original.segments.count == retry.segments.count else { return false }
        var remap = [Int: Int]()
        for (before, after) in zip(original.segments, retry.segments) {
            guard let old = before.speaker.speakerId, let new = after.speaker.speakerId,
                  abs(before.startTime - after.startTime) < 0.1,
                  abs(before.endTime - after.endTime) < 0.1,
                  remap[old] == nil || remap[old] == new else { return false }
            remap[old] = new
        }
        let groups = Dictionary(grouping: remap.keys) { remap[$0] }
        guard groups.count == counts.count - 1,
              let pair = groups.values.first(where: { $0.count == 2 }),
              pair.contains(where: { counts[$0] == 1 }),
              pair.contains(where: { counts[$0, default: 0] > 1 }),
              let distance = original.centroidCosineDistance(between: pair[0], and: pair[1])
        else { return false }
        return distance < 0.18
    }
    #endif

    struct SpeakerTurn {
        let id: Int
        let start: TimeInterval
        let end: TimeInterval
    }

    static func speaker(forStart start: TimeInterval, end: TimeInterval, turns: [SpeakerTurn]) -> Int? {
        var overlapBySpeaker: [Int: TimeInterval] = [:]
        for turn in turns {
            let overlap = min(end, turn.end) - max(start, turn.start)
            if overlap > 0 { overlapBySpeaker[turn.id, default: 0] += overlap }
        }
        if let best = overlapBySpeaker.max(by: { $0.value < $1.value })?.key {
            return best
        }
        let mid = (start + end) / 2
        return turns.min(by: {
            abs(($0.start + $0.end) / 2 - mid) < abs(($1.start + $1.end) / 2 - mid)
        })?.id
    }

    static func splitBySpeaker(_ segments: [EngineTranscriptSegment], turns: [SpeakerTurn]) -> [EngineTranscriptSegment] {
        var output: [EngineTranscriptSegment] = []
        for segment in segments {
            guard let words = segment.words, words.count > 1 else {
                var labeled = segment
                labeled.speakerID = speaker(forStart: segment.start, end: segment.end, turns: turns)
                output.append(labeled)
                continue
            }
            // Group consecutive words by speaker.
            var runs: [(speaker: Int?, words: [EngineWord])] = []
            for word in words {
                let id = speaker(forStart: word.start, end: word.end, turns: turns)
                if let last = runs.last, last.speaker == id {
                    runs[runs.count - 1].words.append(word)
                } else {
                    runs.append((id, [word]))
                }
            }
            if runs.count == 1 {
                var labeled = segment
                labeled.speakerID = runs[0].speaker
                output.append(labeled)
                continue
            }
            // Timings may cover only part of the utterance. Locate boundaries
            // in the decoder text instead of replacing it with aligned words.
            var boundaries = [segment.text.startIndex]
            var cursor = segment.text.startIndex
            for (index, run) in runs.enumerated() {
                var anchored = false
                for word in run.words {
                    let token = stripSpecialTokens(word.text)
                    guard !token.isEmpty,
                          let range = segment.text[cursor...].range(of: token) else { continue }
                    if !anchored && index > 0 { boundaries.append(range.lowerBound) }
                    anchored = true
                    cursor = range.upperBound
                }
            }
            guard boundaries.count == runs.count else {
                var labeled = segment
                labeled.speakerID = speaker(forStart: segment.start, end: segment.end, turns: turns)
                output.append(labeled)
                continue
            }
            boundaries.append(segment.text.endIndex)
            for (index, run) in runs.enumerated() {
                let text = String(segment.text[boundaries[index]..<boundaries[index + 1]])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard TranscriptSegment.hasVisibleText(text), let first = run.words.first, let last = run.words.last else { continue }
                output.append(EngineTranscriptSegment(
                    start: first.start,
                    end: last.end,
                    text: text,
                    averageLogProbability: segment.averageLogProbability,
                    noSpeechProbability: segment.noSpeechProbability,
                    words: run.words,
                    speakerID: run.speaker
                ))
            }
        }
        return output
    }

    /// WhisperKit segment text can carry decoder control tokens like
    /// startoftranscript, language ids, and timestamp markers in pipe-bracket
    /// form. They are decoder markup, not speech, so strip them before the
    /// text is stored or indexed by language spans.
    private static func stripSpecialTokens(_ text: String) -> String {
        text.replacingOccurrences(
            of: "<\\|[^|]*\\|>",
            with: "",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// WhisperKit repository downloader. Wraps `WhisperKit.download` so the
/// install state machine owns progress/verification while the package owns
/// Hugging Face snapshot layout and resume. `downloadBase` points the hub
/// cache inside the app-owned model directory so bytes land where the store
/// expects them.
public struct WhisperKitModelDownloader: ModelContentDownloader {
    public init() {}

    public func download(
        descriptor: ModelDescriptor,
        into directory: URL,
        progress: @Sendable @escaping (Int64, Int64?) -> Void
    ) async throws -> URL {
        guard case .whisperKitRepository(let variant, let repo) = descriptor.installMethod else {
            throw PhoneAIError.unsupportedInstallMethod("WhisperKitModelDownloader only handles .whisperKitRepository")
        }
        let expected = descriptor.expectedBytes
        let resolved = try await WhisperKit.download(
            variant: variant,
            downloadBase: directory,
            from: repo,
            progressCallback: { p in
                if let expected, expected > 0 {
                    progress(Int64(p.fractionCompleted * Double(expected)), expected)
                } else {
                    progress(p.completedUnitCount, p.totalUnitCount > 0 ? p.totalUnitCount : nil)
                }
            }
        )
        // WhisperKit otherwise attempts to fetch the tokenizer on first use,
        // even with download disabled. Populate its local search path now.
        _ = try await ModelUtilities.loadTokenizer(
            for: variant == "small" ? .small : .largev3, tokenizerFolder: resolved
        )
        return resolved
    }

    public func verify(descriptor: ModelDescriptor, installedAt directory: URL) async -> Bool {
        let fm = FileManager.default
        var sawCompiledModel = false
        var sawConfig = false
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey]
        ) else { return false }
        while let url = enumerator.nextObject() as? URL {
            if url.pathExtension == "mlmodelc" { sawCompiledModel = true }
            if url.lastPathComponent == "config.json" { sawConfig = true }
        }
        return sawCompiledModel && sawConfig
    }
}
#endif
