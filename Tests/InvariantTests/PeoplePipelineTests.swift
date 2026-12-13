#if os(macOS)
import XCTest
import AVFoundation
import CryptoKit
@testable import PhoneAI
import PhoneIntegration
import PhoneStorage
import RecorderContracts
import AudioCapture

final class PeoplePipelineTests: XCTestCase {
    func testRealModels() async throws {
        guard ProcessInfo.processInfo.environment["PEOPLE_E2E"] == "1" else { throw XCTSkip("Run Scripts/people-e2e.sh") }
        checkSplitPreservesText()
        let root = URL.cachesDirectory.appending(path: "NoTouch-People")
        let policy = Foreground()
        let counts = SegmentCounts()
        let speech = try PhoneAI.makeSpeechAdapter(
            modelsRoot: root,
            diagnostics: { event in
                print(event.name, event.payload)
                counts.record(event)
            }
        )
        XCTAssertEqual(speech.engineIdentifier, "whisperkit")
        if await speech.readiness() != .ready { try await speech.installModel() }
        guard let directory = await speech.resolvedInstallDirectory() else { throw RecorderError.modelNotReady }
        if !SpeakerModels.isInstalled(forSpeechInstall: directory) {
            try await SpeakerModels.install(forSpeechInstall: directory)
        }
        check(SpeakerModels.isInstalled(forSpeechInstall: directory), "model install")
        let folder = URL.temporaryDirectory.appending(path: "People-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SQLiteArchiveStore(directory: folder.appending(path: "archive"))
        try await store.prepare()
        let coordinator = SessionCoordinator(
            receiveService: PhoneReceiveService(archiveStore: store), store: store, transcriber: speech,
            intelligence: try PhoneAI.makeTextAdapter(modelsRoot: root), allowsTextModel: { await policy.active }
        )
        let a = try render(first, in: folder)
        let b = try render(second, in: folder)
        let c = try render(third, in: folder)
        var legacy = [TranscriptSegment]()
        var oldIDs = Set<UUID>()
        for (name, clips) in [("enroll", [a]), ("recognize", [b, c]), ("scan", [a])] {
            let session = UUID()
            let start = Date()
            var ids = [UUID]()
            for (index, clip) in clips.enumerated() {
                let chunk = makeMetadata(sessionID: session, sequence: index, data: clip.0,
                                         wallStartedAt: start.addingTimeInterval(Double(index * 60)))
                ids.append(chunk.id)
                _ = try await coordinator.ingestChunk(data: clip.0, metadata: chunk)
                if name == "scan" {
                    let original = legacy.map {
                        TranscriptSegment(chunkID: chunk.id, sessionID: session, startTime: $0.startTime,
                                          endTime: $0.endTime, wallStartTime: start.addingTimeInterval($0.startTime), text: $0.text)
                    }
                    oldIDs = Set(original.map(\.id))
                    try await store.upsertTranscriptSegments(original)
                    try await store.beginVoiceScan(expectedCount: 1)
                } else {
                    try await store.enqueueAnalysisJob(AnalysisJob(kind: .transcription, chunkID: chunk.id))
                }
            }
            let summary = await coordinator.processAnalysisQueue(isManual: true)
            let rows = try await store.transcriptSegments(sessionID: session)
            let groups = try await store.conversationGroups(sessionID: session)
            let matches = try await store.voiceMatches(chunks: Set(ids))
            let profiles = try await store.voiceProfiles()
            let intact = ids.allSatisfy { id in
                counts.count(id) == rows.filter { $0.chunkID == id }.count
            }
            check(intact && summary.transcriptionJobs == clips.count && !rows.isEmpty && groups.count == 1 &&
                  groups.flatMap(\.segmentIDs) == rows.map(\.id), "\(name) SQLite and regroup")
            if name == "enroll" { legacy = rows }
            if name == "scan" {
                check(!rows.isEmpty && Set(rows.map(\.id)).isDisjoint(with: oldIDs) &&
                      tokens(rows.map(\.text).joined(separator: " ")) == tokens(legacy.map(\.text).joined(separator: " ")),
                      "scan replacement retains transcript")
            }
            for (id, clip) in zip(ids, clips) {
                let segments = rows.filter { $0.chunkID == id }
                let script = clip.1
                for s in segments { print(s.startTime, s.endTime, s.speakerID ?? -1, s.text) }
                let voices = Set(script.map(\.voice))
                let count = Set(segments.compactMap(\.speakerID)).count
                check(count == voices.count, "\(name) speakers \(count)/\(voices.count)")
                var keys = [String: Set<VoiceKey>]()
                var missed = [String]()
                for line in script {
                    let nearby = segments.filter { $0.endTime > line.start - 1 && $0.startTime < line.end + 1 }
                    let words = Set(tokens(nearby.map(\.text).joined(separator: " ")))
                    let expected = Set(tokens(line.text))
                    // Per-line tolerance for synthetic speech and orthography.
                    // This is not an accuracy or shipping threshold.
                    let coverage = Double(words.intersection(expected).count) / Double(expected.count)
                    if coverage < 0.65 { missed.append(line.text) }
                    func overlap(_ s: TranscriptSegment) -> Double { min(s.endTime, line.end) - max(s.startTime, line.start) }
                    if let best = nearby.max(by: { overlap($0) < overlap($1) }), overlap(best) > 0, let speaker = best.speakerID {
                        keys[line.voice, default: []].insert(VoiceKey(id, speaker))
                    } else { keys[line.voice, default: []].insert(VoiceKey(id, -1)) }
                }
                check(missed.isEmpty, "\(name) every line, missing \(missed)")
                let consistent = keys.values.allSatisfy { $0.count == 1 && $0.first?.speaker != -1 } &&
                    Set(keys.values.flatMap { $0 }).count == voices.count
                check(consistent, "\(name) consistent turns")
                if name == "enroll" && consistent {
                    for (voice, set) in keys { try await store.labelVoice(XCTUnwrap(set.first), as: .new(voice)) }
                } else if name != "enroll" {
                    check(["Samantha", "Daniel"].allSatisfy { voice in
                        guard let key = keys[voice]?.first, let match = matches[key] else { return false }
                        return profiles.contains { $0.id == match.person && $0.name == voice }
                    }, "\(name) recognized names")
                }
            }
            let turns = TranscriptPresentation.turns(rows)
            let numbers = TranscriptPresentation.identities(rows, matches: matches)
            check(turns.map(\.text).joined(separator: " ") == rows.map(\.text).joined(separator: " ") &&
                  Set(numbers.values).count == Set(clips.flatMap { $0.1.map(\.voice) }).count, "\(name) UI text and identities")
        }

        await policy.deactivate()
        let pending = makeMetadata(sessionID: UUID(), sequence: 0, data: a.0, wallStartedAt: Date())
        _ = try await coordinator.ingestChunk(data: a.0, metadata: pending)
        try await store.enqueueAnalysisJob(AnalysisJob(kind: .transcription, chunkID: pending.id))
        let background = await coordinator.processAnalysisQueue()
        let labeled = try await store.transcriptSegments(sessionID: pending.sessionID)
        let groups = try await store.conversationGroups(sessionID: pending.sessionID)
        let next = try await store.nextAnalysisJob(kind: .transcription)
        check(background.transcriptionJobs == 1 && next == nil &&
              Set(labeled.compactMap(\.speakerID)).count == 2, "background speakers without deferral")
        check(background.regroupedSessions == 0 && background.intelligenceJobs == 0 && groups.isEmpty,
              "background defers regroup and intelligence")

        // Load the real Whisper model through an isolated path with no sibling
        // speaker install. Never move or modify the user's cached models.
        let isolated = folder.appending(path: "whisper")
        try FileManager.default.createSymbolicLink(at: isolated, withDestinationURL: directory)
        try await speech.engine.load(installedAt: isolated)
        let retry = makeMetadata(sessionID: UUID(), sequence: 0, data: a.0, wallStartedAt: Date())
        _ = try await coordinator.ingestChunk(data: a.0, metadata: retry)
        try await store.enqueueAnalysisJob(AnalysisJob(kind: .transcription, chunkID: retry.id))
        let failed = await coordinator.processAnalysisQueue()
        let original = try await store.transcriptSegments(sessionID: retry.sessionID)
        let queued = try await store.nextAnalysisJob(kind: .transcription)
        check(failed.transcriptionJobs == 1 && queued?.chunkID == retry.id && queued?.needsSpeakers == true &&
              !original.isEmpty && original.allSatisfy { $0.speakerID == nil }, "missing models retain text and queue retry")

        try await speech.engine.load(installedAt: isolated)
        let repeated = await coordinator.processAnalysisQueue()
        let unchanged = try await store.transcriptSegments(sessionID: retry.sessionID)
        let stillQueued = try await store.nextAnalysisJob(kind: .transcription)
        check(repeated.transcriptionJobs == 1 && unchanged == original && stillQueued?.id == queued?.id &&
              stillQueued?.needsSpeakers == true, "failed replacement keeps text without spinning")

        // Cancel the drain after real inference, immediately before persistence.
        counts.expireNextClip()
        await Task { _ = await coordinator.processAnalysisQueue() }.value
        let expired = try await store.nextAnalysisJob(kind: .transcription)
        let untouched = try await store.transcriptSegments(sessionID: retry.sessionID)
        check(expired?.id == queued?.id && expired?.attemptCount == 3 && expired?.needsSpeakers == true &&
              untouched == original, "expiration preserves original rows and queued retry")
        _ = await coordinator.processAnalysisQueue()
        let fixed = try await store.transcriptSegments(sessionID: retry.sessionID)
        let remaining = try await store.nextAnalysisJob(kind: .transcription)
        check(remaining == nil && Set(fixed.compactMap(\.speakerID)).count == 2 &&
              fixed.map(\.text) == labeled.map(\.text) &&
              Set(fixed.map(\.id)).isDisjoint(with: original.map(\.id)), "later background retry replaces once with speakers")
    }

    // Alignment can omit words. The decoder text remains authoritative.
    func testAlignmentGap() { checkSplitPreservesText() }

    private func checkSplitPreservesText() {
        let raw = EngineTranscriptSegment(start: 0, end: 6, text: "موعدنا بكرة next week confirmed", words: [
            EngineWord(text: "موعدنا", start: 0, end: 1),
            EngineWord(text: " next", start: 3, end: 4),
            EngineWord(text: " week", start: 4, end: 5)
        ])
        let split = WhisperKitSpeechEngine.splitBySpeaker([raw], turns: [
            .init(id: 0, start: 0, end: 2), .init(id: 1, start: 3, end: 6)
        ])
        check(split.map(\.text).joined(separator: " ") == raw.text && split.map(\.speakerID) == [0, 1],
              "partial word alignment preserves text across speakers")
    }

    // Compare the adapter's output count before persistence with the rows
    // returned to the library, including after a transactional replacement.
    private final class SegmentCounts: @unchecked Sendable {
        private let lock = NSLock()
        private var counts = [UUID: Int]()

        private var expire = false

        func expireNextClip() { lock.withLock { expire = true } }

        func record(_ event: DiagnosticsEvent) {
            guard event.name == "transcription.completed",
                  let chunk = event.payload["chunkID"].flatMap(UUID.init(uuidString:)),
                  let count = event.payload["segments"].flatMap(Int.init) else { return }
            lock.withLock {
                counts[chunk] = count
                if expire {
                    expire = false
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }

        func count(_ id: UUID) -> Int? { lock.withLock { counts[id] } }
    }

    private actor Foreground {
        var active = true
        func deactivate() { active = false }
    }

    private func makeMetadata(
        sessionID: UUID,
        sequence: Int,
        data: Data,
        wallStartedAt: Date
    ) -> AudioChunkMetadata {
        AudioChunkMetadata(
            id: UUID(),
            sessionID: sessionID,
            fileName: String(format: "chunk-%06d.m4a", sequence),
            format: AudioChunkFormat(container: "m4a", codec: "aac", sampleRate: 16_000, channelCount: 1),
            integrity: ChunkIntegrity(
                sha256Hex: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                byteCount: data.count,
                duration: 60,
                sequenceNumber: sequence,
                monotonicStartSeconds: Double(sequence * 60),
                monotonicEndSeconds: Double((sequence + 1) * 60),
                wallStartedAt: wallStartedAt,
                wallEndedAt: wallStartedAt.addingTimeInterval(60)
            )
        )
    }

    private struct Line {
        let voice: String
        let text: String
        let start: Double
        let end: Double
    }

    // Non-overlapping synthetic voices are proxies, not human accuracy evidence.
    private func render(_ script: [(String, String)], in folder: URL) throws -> (Data, [Line]) {
        let rate = 16_000
        let frames = rate * Int(ChunkedCaptureService.defaultChunkDuration)
        var samples = [Float](repeating: 0, count: frames)
        var lines = [Line]()
        for (i, pair) in script.enumerated() {
            let url = folder.appending(path: UUID().uuidString + ".aiff")
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/say")
            process.arguments = ["-v", pair.0, "-r", "155", "-o", url.path, pair.1]
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw RecorderError.notFound }
            let utterance = try AudioChunkDecoder.decode(fileAt: url)
            let offset = i * frames / script.count + rate / 3
            let end = offset + utterance.samples.count
            guard end < (i + 1) * frames / script.count else {
                throw PhoneAIError.inputExceedsBound(pair.1)
            }
            samples.replaceSubrange(offset..<end, with: utterance.samples)
            lines.append(Line(voice: pair.0, text: pair.1, start: Double(offset) / Double(rate), end: Double(end) / Double(rate)))
        }
        let url = folder.appending(path: UUID().uuidString + ".m4a")
        try autoreleasepool {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 32000
            ])
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(frames)))
            buffer.frameLength = UInt32(frames)
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: frames) }
            try file.write(from: buffer)
        }
        return (try Data(contentsOf: url), lines)
    }

    private func check(_ ok: Bool, _ name: String) {
        print(ok ? "PASS" : "FAIL", name)
        XCTAssertTrue(ok, name)
    }

    private func tokens(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "[أإآ]", with: "ا", options: .regularExpression)
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }


    private let third = [
        ("Daniel", "Our flight to London is leaving on Sunday evening."),
        ("Samantha", "The airport bus will stop outside the shopping center."),
        ("Daniel", "Can you please bring the keys to the apartment?"),
        ("Samantha", "I left them in the kitchen beside the coffee machine."),
        ("Daniel", "We have a reservation at the Italian restaurant."),
        ("Samantha", "My sister will meet us at the front entrance."),
        ("Daniel", "The museum is closed for repairs until next month."),
        ("Samantha", "Let's take a walk along the river after dinner.")
    ]
    private let first = [
        ("Samantha", "Good morning everyone, welcome to the weekly planning meeting."),
        ("Daniel", "The train leaves the station at seven tomorrow morning."),
        ("Samantha", "Please bring the blue folder with the hotel reservations."),
        ("Daniel", "I already printed the tickets for the entire team."),
        ("Samantha", "We should call the driver before we leave the office."),
        ("Daniel", "The weather forecast says heavy rain on Friday afternoon."),
        ("Samantha", "Remember to pack a warm jacket and an umbrella."),
        ("Daniel", "Thank you very much, I will see you tomorrow.")
    ]
    private let second = [
        ("Daniel", "The customer asked for a copy of the final report."),
        ("Samantha", "I sent the documents to the manager yesterday afternoon."),
        ("Majed", "السلام عليكم موعد الاجتماع اليوم في مدينة الرياض"),
        ("Daniel", "Please check the address before you send the package."),
        ("Samantha", "The new computer is waiting in the conference room."),
        ("Majed", "راح نرسل رابط Zoom على الإيميل بعد الاجتماع"),
        ("Daniel", "The delivery truck should arrive before the lunch break."),
        ("Samantha", "We have enough chairs for everyone in the building."),
        ("Majed", "شكرا لكم ونشوفكم بكرة في المكتب")
    ]
}
#endif
