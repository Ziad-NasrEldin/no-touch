import Foundation
import Testing
@testable import PhoneAI
import PhoneIntegration
import PhoneStorage
import RecorderContracts

private func makeTempDir(_ prefix: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private actor StubTextEngine: TextIntelligenceEngine {
    let engineIdentifier = "stub-text"
    let modelVersion = "stub-text-v1"
    let requiresModelInstall = false

    var loadCount = 0
    var unloadCount = 0
    var completeCount = 0
    var cannedResponse: String

    init(response: String) {
        self.cannedResponse = response
    }

    func load(installedAt directory: URL?) async throws {
        loadCount += 1
    }

    func unload() async {
        unloadCount += 1
    }

    func complete(_ request: TextCompletionRequest) async throws -> TextCompletionResult {
        completeCount += 1
        return TextCompletionResult(text: cannedResponse)
    }
}

private actor CancellableSpeechAdapter: SpeechTranscriptionAdapterProtocol {
    var callCount = 0
    var shouldCancelFirst = true

    func readiness() async -> ModelReadinessState { .ready }

    func transcribe(audioFileURL: URL, chunk: AudioChunkMetadata) async throws -> [TranscriptSegment] {
        callCount += 1
        if shouldCancelFirst && callCount == 1 {
            throw CancellationError()
        }
        return [TranscriptSegment(
            chunkID: chunk.id,
            sessionID: chunk.sessionID,
            startTime: 0,
            endTime: 5,
            text: "مرحبا بك"
        )]
    }
}

private actor NoOpTextAdapter: TextIntelligenceAdapterProtocol {
    func readiness() async -> ModelReadinessState { .ready }
    func proposeConversationGroups(sessionID: UUID, segments: [TranscriptSegment]) async throws -> [ConversationGroup] { [] }
    func generateMetadata(conversationID: UUID, segments: [TranscriptSegment]) async throws -> GeneratedConversationMetadata {
        GeneratedConversationMetadata(conversationID: conversationID, modelVersion: "noop")
    }
}

private actor ConcurrencyTracker {
    var current = 0
    var peak = 0
    func enter() {
        current += 1
        peak = max(peak, current)
    }
    func exit() {
        current -= 1
    }
}

// MARK: - Model Validation, Grounding, Language Spans & Resource Safety

@Suite struct PhoneAIInvariantTests {
    @Test func modelDescriptorValidationRejectsEnglishOnlyAndInsufficientHeadroom() throws {
        let englishWhisper = ModelDescriptor(
            id: "whisper-small-en",
            kind: .speech,
            displayName: "Whisper Small EN",
            modelVersion: "openai_whisper-small.en",
            installMethod: .whisperKitRepository(variant: "small.en", repo: "argmaxinc/whisperkit-coreml"),
            expectedBytes: 500_000_000,
            minimumFreeBytes: 1_000_000_000,
            languages: ["ar", "en"]
        )
        #expect(!englishWhisper.isMultilingualArabicCapable)
        #expect(throws: PhoneAIError.self) {
            try englishWhisper.validate()
        }

        let noArabic = ModelDescriptor(
            id: "english-only-llm",
            kind: .textIntelligence,
            displayName: "EN Only",
            modelVersion: "en-only-v1",
            installMethod: .mlxRepository(id: "example/en-only", revision: "main"),
            expectedBytes: 500_000_000,
            minimumFreeBytes: 1_000_000_000,
            languages: ["en"]
        )
        #expect(!noArabic.isMultilingualArabicCapable)
        #expect(throws: PhoneAIError.self) {
            try noArabic.validate()
        }

        let lowHeadroom = ModelDescriptor(
            id: "low-headroom",
            kind: .textIntelligence,
            displayName: "Low Headroom",
            modelVersion: "v1",
            installMethod: .mlxRepository(id: "example/qwen", revision: "main"),
            expectedBytes: 1_000_000_000,
            minimumFreeBytes: 500_000_000,
            languages: ["ar", "en"]
        )
        #expect(throws: PhoneAIError.self) {
            try lowHeadroom.validate()
        }
    }

    @Test func metadataParserEnforcesGroundingDropsHallucinatedOwnersAndStripsThinkBlocks() throws {
        let sessionID = UUID()
        let chunkID = UUID()
        let convID = UUID()
        let s1 = TranscriptSegment(chunkID: chunkID, sessionID: sessionID, startTime: 0, endTime: 10,
                                   text: "اتفقنا مع فهد نطلق النسخة الجديدة يوم الخميس")
        let s2 = TranscriptSegment(chunkID: chunkID, sessionID: sessionID, startTime: 10, endTime: 20,
                                   text: "لازم نراجع خطة الاختبار قبل الإطلاق")
        let refMap = ["S1": s1, "S2": s2]
        let transcriptText = "\(s1.text) \(s2.text)"
        let categories = ["عمل", "شخصي"]

        let raw = """
        <think>reasoning that must be stripped before JSON parsing</think>
        {
          "title": "خطة إطلاق النسخة",
          "title_refs": ["S1"],
          "summary": "ملخص غير موثق",
          "summary_refs": ["S99"],
          "category": "عمل",
          "decisions": [
            {"text": "إطلاق النسخة يوم الخميس", "refs": ["S1"]},
            {"text": "قرار مخترع بلا مرجع", "refs": ["S42"]}
          ],
          "action_items": [
            {"text": "مراجعة خطة الاختبار", "owner": "فهد", "due": "2026-12-10", "refs": ["S2"]},
            {"text": "مهمة بمالك مخترع", "owner": "سارة", "due": null, "refs": ["S1"]},
            {"text": "مهمة بلا مرجع", "owner": null, "due": null, "refs": []}
          ]
        }
        """

        let parsed = try MetadataResponseParser.parse(
            raw: raw,
            conversationID: convID,
            refMap: refMap,
            categories: categories,
            transcriptText: transcriptText,
            modelVersion: "test-v1"
        )

        #expect(parsed.title == "خطة إطلاق النسخة")
        // R1-5: summary_refs supplied with zero valid refs -> summary dropped
        #expect(parsed.summary == nil)
        #expect(parsed.suggestedCategory == "عمل")
        #expect(parsed.decisions.count == 1)
        #expect(parsed.decisions[0].sources.map(\.segmentID) == [s1.id])
        #expect(parsed.actionItems.count == 2)
        // Literal owner in transcript kept; hallucinated owner stripped
        #expect(parsed.actionItems[0].owner == "فهد")
        #expect(parsed.actionItems[1].owner == nil)
    }

    @Test func metadataParserKeepsTitleWhenRefsKeyOmittedButDropsOnEmptyRefsArray() throws {
        let seg = TranscriptSegment(chunkID: UUID(), sessionID: UUID(), startTime: 0, endTime: 5, text: "كلام عام")
        let refMap = ["S1": seg]

        let omittedRefs = try MetadataResponseParser.parse(
            raw: #"{"title": "عنوان شامل", "summary": "ملخص شامل", "category": "غير موجودة"}"#,
            conversationID: UUID(),
            refMap: refMap,
            categories: ["عمل"],
            transcriptText: seg.text,
            modelVersion: "v1"
        )
        #expect(omittedRefs.title == "عنوان شامل")
        #expect(omittedRefs.summary == "ملخص شامل")
        #expect(omittedRefs.suggestedCategory == nil)

        let emptyRefs = try MetadataResponseParser.parse(
            raw: #"{"title": "عنوان مرفوض", "title_refs": []}"#,
            conversationID: UUID(),
            refMap: refMap,
            categories: ["عمل"],
            transcriptText: seg.text,
            modelVersion: "v1"
        )
        #expect(emptyRefs.title == nil)
    }

    @Test func promptRendererEnforcesBoundsAndWrapsTranscriptInDataFence() {
        let sessionID = UUID()
        let chunkID = UUID()
        let segments = (0..<20).map { i in
            TranscriptSegment(
                chunkID: chunkID,
                sessionID: sessionID,
                startTime: Double(i * 10),
                endTime: Double((i + 1) * 10),
                text: "Segment number \(i) with enough Arabic and English words: السلام عليكم \(i)"
            )
        }

        let rendered = TranscriptPromptRenderer.render(
            segments: segments,
            maxSegments: 10,
            maxCharacters: 350,
            categories: ["عمل", "شخصي"]
        )
        #expect(rendered.text.contains("<transcript>"))
        #expect(rendered.text.contains("</transcript>"))
        #expect(rendered.omittedCount > 0)
        // Head and tail kept, middle dropped
        #expect(rendered.refMap["S1"] != nil)
        #expect(rendered.refMap["S10"] != nil)
    }

    @Test func languageSpanDeriverPreservesArabicEnglishCodeSwitching() {
        let text = "اليوم عندنا deploy للـ backend في الرياض"
        let words = [
            EngineWord(text: "اليوم", start: 0.0, end: 0.5),
            EngineWord(text: "عندنا", start: 0.5, end: 1.0),
            EngineWord(text: "deploy", start: 1.0, end: 1.6),
            EngineWord(text: "للـ", start: 1.6, end: 1.9),
            EngineWord(text: "backend", start: 1.9, end: 2.5),
            EngineWord(text: "في", start: 2.5, end: 2.8),
            EngineWord(text: "الرياض", start: 2.8, end: 3.4)
        ]
        let spans = LanguageSpanDeriver.spans(
            text: text,
            words: words,
            detectedLanguage: "ar",
            segmentStart: 0,
            segmentEnd: 3.4
        )
        #expect(spans.map(\.languageCode) == ["ar", "en", "ar", "en", "ar"])
        for span in spans {
            #expect(span.textRangeStart <= span.textRangeEnd)
            #expect(span.startTime <= span.endTime)
        }
    }

    @Test func modelExecutionGateStrictlySerializesConcurrentInference() async throws {
        let gate = ModelExecutionGate()
        let tracker = ConcurrencyTracker()

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    try await gate.withExclusiveAccess {
                        await tracker.enter()
                        try await Task.sleep(for: .milliseconds(10))
                        await tracker.exit()
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(await tracker.peak == 1)
    }

    @Test func textAdapterRefusesExecutionWhenForegroundGuardIsFalseAndUnloadsCleanly() async throws {
        let dir = try makeTempDir("TextGuard")
        let engine = StubTextEngine(response: #"{"title":"عنوان","title_refs":["S1"]}"#)
        let install = try ModelInstallController(descriptor: PhoneAIModelCatalog.qwen3_1_7b_4bit, rootDirectory: dir)
        let gate = ModelExecutionGate()

        let blocked = TextIntelligenceAdapter(
            engine: engine,
            installController: install,
            gate: gate,
            canExecuteModel: { false }
        )
        let seg = TranscriptSegment(chunkID: UUID(), sessionID: UUID(), startTime: 0, endTime: 5, text: "اختبار")
        await #expect(throws: CancellationError.self) {
            _ = try await blocked.generateMetadata(conversationID: UUID(), segments: [seg])
        }
        #expect(await engine.loadCount == 0)
        #expect(await engine.completeCount == 0)

        let allowed = TextIntelligenceAdapter(
            engine: engine,
            installController: install,
            gate: gate,
            canExecuteModel: { true }
        )
        let meta = try await allowed.generateMetadata(conversationID: UUID(), segments: [seg])
        #expect(meta.title == "عنوان")
        await allowed.unloadEngine()
        #expect(await engine.unloadCount == 1)
    }

    @Test func analysisJobRunnerTaskCancellationDoesNotPoisonFutureRuns() async throws {
        let dir = try makeTempDir("JobRunnerR1_1")
        let store = SQLiteArchiveStore(directory: dir)
        try await store.prepare()

        let sessionID = UUID()
        let chunkID1 = UUID()
        let chunkID2 = UUID()
        let dummyFile = dir.appendingPathComponent("dummy.m4a")
        try Data("stub".utf8).write(to: dummyFile)

        let job1 = AnalysisJob(kind: .transcription, chunkID: chunkID1)
        let job2 = AnalysisJob(kind: .transcription, chunkID: chunkID2)
        try await store.enqueueAnalysisJob(job1)
        try await store.enqueueAnalysisJob(job2)

        let speech = CancellableSpeechAdapter()
        let runner = AnalysisJobRunner(dependencies: .init(
            archive: store,
            transcriber: speech,
            intelligence: NoOpTextAdapter(),
            audioFileResolver: { _ in dummyFile },
            chunkMetadataResolver: { id in
                AudioChunkMetadata(
                    id: id,
                    sessionID: sessionID,
                    fileName: "chunk.m4a",
                    format: AudioChunkFormat(container: "m4a", codec: "aac", sampleRate: 16_000),
                    integrity: ChunkIntegrity(
                        sha256Hex: "abc", byteCount: 4, duration: 5, sequenceNumber: 0,
                        monotonicStartSeconds: 0, monotonicEndSeconds: 5,
                        wallStartedAt: Date(), wallEndedAt: Date().addingTimeInterval(5)
                    )
                )
            }
        ))

        let first = try #require(try await runner.runNextQueuedJob(kind: .transcription))
        #expect(first.state == .cancelled)

        // Subsequent job still executes (R1-1 regression)
        let second = try #require(try await runner.runNextQueuedJob(kind: .transcription))
        #expect(second.state == .succeeded)
    }

    @Test func conversationRegroupingPreservesExistingGroupIDsAcrossLateChunks() {
        let sessionID = UUID()
        let existingID = UUID()
        let seg1 = UUID()
        let seg2 = UUID()
        let seg3 = UUID()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        let existing = [
            ConversationGroup(
                id: existingID,
                sessionID: sessionID,
                segmentIDs: [seg1, seg2],
                isProvisional: true,
                startedAt: t0,
                endedAt: t0 + 60
            )
        ]
        let proposals = [
            ConversationGroup(
                id: UUID(), // fresh UUID emitted by heuristic
                sessionID: sessionID,
                segmentIDs: [seg1, seg2, seg3],
                isProvisional: false,
                startedAt: t0,
                endedAt: t0 + 120
            )
        ]

        let plan = ConversationRegrouping.plan(proposals: proposals, existing: existing)
        #expect(plan.upserts.count == 1)
        #expect(plan.upserts[0].id == existingID)
        #expect(plan.disbandedIDs.isEmpty)
        #expect(plan.intelligenceTargets == [existingID])
    }

    @Test func contractFormatAndSessionLifecycleInvariantsHold() {
        let mono = AudioChunkFormat(container: "m4a", codec: "aac", sampleRate: 16_000, channelCount: 1)
        #expect(mono.isValidMonoCaptureFormat)
        let stereo = AudioChunkFormat(container: "m4a", codec: "aac", sampleRate: 16_000, channelCount: 2)
        #expect(!stereo.isValidMonoCaptureFormat)
        let nanRate = AudioChunkFormat(container: "m4a", codec: "aac", sampleRate: .nan, channelCount: 1)
        #expect(!nanRate.isValidMonoCaptureFormat)

        #expect(SessionState.idle.canTransition(to: .recording))
        #expect(!SessionState.idle.canTransition(to: .paused))
        #expect(SessionState.recording.canTransition(to: .paused))
        #expect(SessionState.recording.canTransition(to: .interrupted))
        #expect(SessionState.recording.canTransition(to: .stopped))
        // Stopped is strictly terminal
        for state in SessionState.allCases {
            #expect(!SessionState.stopped.canTransition(to: state))
        }
    }

    @Test func audioDecoderFailsVisiblyOnCorruptFileWithoutTrapping() throws {
        let dir = try makeTempDir("CorruptAudio")
        let badFile = dir.appendingPathComponent("not-audio.m4a")
        try Data("definitely not valid audio".utf8).write(to: badFile)

        #expect(throws: PhoneAIError.self) {
            _ = try AudioChunkDecoder.decode(fileAt: badFile)
        }
    }
}
