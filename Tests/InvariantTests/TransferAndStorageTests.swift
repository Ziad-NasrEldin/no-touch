import CryptoKit
import Foundation
import Testing
@testable import AudioCapture
@testable import WatchCapture
@testable import PhoneStorage
import RecorderContracts

private func makeTempDir(_ prefix: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func makeChunk(
    id: UUID = UUID(),
    sessionID: UUID = UUID(),
    sequence: Int = 0,
    data: Data,
    sha256Override: String? = nil,
    wallStartedAt: Date = Date()
) -> AudioChunkMetadata {
    AudioChunkMetadata(
        id: id,
        sessionID: sessionID,
        fileName: String(format: "chunk-%06d.m4a", sequence),
        format: AudioChunkFormat(container: "m4a", codec: "aac", sampleRate: 16_000, channelCount: 1),
        integrity: ChunkIntegrity(
            sha256Hex: sha256Override ?? sha256Hex(data),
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

private final class RecordingWatchTransport: WatchChunkTransport, @unchecked Sendable {
    private let lock = NSLock()
    var sentChunkIDs: [UUID] = []
    var outstanding: Set<UUID> = []

    var events: AsyncStream<TransportEvent> {
        AsyncStream { $0.finish() }
    }

    func activate() async throws {}

    func send(fileAt url: URL, chunk: AudioChunkMetadata) async throws {
        lock.withLock { sentChunkIDs.append(chunk.id) }
    }

    func outstandingChunkIDs() -> Set<UUID> {
        lock.withLock { outstanding }
    }
}

private actor Counter {
    var count = 0
    func increment() { count += 1 }
}

// MARK: - Phone Receive & Transfer Contract

@Suite struct TransferContractTests {
    @Test func corruptChunkIsRejectedNeverAckedOrStored() async throws {
        let dir = try makeTempDir("TransferCorrupt")
        let onStored = Counter()
        let receiver = PhoneReceiveService(directory: dir, onChunkStored: { _ in
            await onStored.increment()
        })
        let bytes = Data("real-audio-payload".utf8)
        let badMeta = makeChunk(data: bytes, sha256Override: String(repeating: "0", count: 64))

        await #expect(throws: RecorderError.integrityMismatch) {
            _ = try await receiver.storeReceivedChunk(data: bytes, metadata: badMeta)
        }
        #expect(await onStored.count == 0)
        #expect(await receiver.receivedChunks(sessionID: badMeta.sessionID).isEmpty)
    }

    @Test func verifiedChunkIsStoredExcludedFromBackupAndDeduplicated() async throws {
        let dir = try makeTempDir("TransferDedup")
        let onStored = Counter()
        let receiver = PhoneReceiveService(directory: dir, onChunkStored: { _ in
            await onStored.increment()
        })
        let bytes = Data("verified-chunk-bytes-001".utf8)
        let meta = makeChunk(data: bytes)

        let firstAck = try await receiver.storeReceivedChunk(data: bytes, metadata: meta)
        #expect(firstAck.matches(chunk: meta))
        #expect(await onStored.count == 1)

        // Verify cloud backup exclusion on stored file
        let storedURL = try #require(try await receiver.archiveStore.audioFileURL(chunkID: meta.id))
        let values = try storedURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)

        // Duplicate delivery re-acks without firing onChunkStored again
        let secondAck = try await receiver.storeReceivedChunk(data: bytes, metadata: meta)
        #expect(secondAck.matches(chunk: meta))
        #expect(await onStored.count == 1)
    }

    @Test func tombstonedChunkNeverResurrectsOnLateDelivery() async throws {
        let dir = try makeTempDir("TransferTombstone")
        let onStored = Counter()
        let receiver = PhoneReceiveService(directory: dir, onChunkStored: { _ in
            await onStored.increment()
        })
        let bytes = Data("deleted-chunk-bytes".utf8)
        let meta = makeChunk(data: bytes)

        try await receiver.prepare()
        try await receiver.archiveStore.applyDeletionIntent(
            DeletionIntent(target: .chunk, targetID: meta.id)
        )

        // Late delivery returns an ack (so Watch purges its copy) but does NOT store or enqueue
        let ack = try await receiver.storeReceivedChunk(data: bytes, metadata: meta)
        #expect(ack.matches(chunk: meta))
        #expect(await onStored.count == 0)
        #expect(try await receiver.archiveStore.audioFileURL(chunkID: meta.id) == nil)
    }

    @Test func watchRetainsFileUntilVerifiedAckAndSupportsCaseInsensitiveDigest() async throws {
        let dir = try makeTempDir("WatchAck")
        let paths = try CapturePaths.makeCustom(root: dir)
        let bytes = Data("watch-audio-bytes".utf8)
        let meta = makeChunk(data: bytes, sha256Override: sha256Hex(bytes).uppercased())

        let chunkDir = paths.chunksDirectory(sessionID: meta.sessionID)
        try FileManager.default.createDirectory(at: chunkDir, withIntermediateDirectories: true)
        let fileURL = paths.url(for: meta)
        try bytes.write(to: fileURL)

        let transport = RecordingWatchTransport()
        let service = WatchTransferService(directory: dir, transport: transport)
        try await service.enqueueForTransfer(meta)

        // File stays on Watch while awaiting ack
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        // Mismatched digest ack does NOT delete the Watch copy
        let wrongAck = TransferAcknowledgment(
            chunkID: meta.id,
            sessionID: meta.sessionID,
            status: .acknowledged,
            acknowledgedAt: Date(),
            verifiedSHA256Hex: String(repeating: "f", count: 64),
            storedByteCount: bytes.count
        )
        try await service.apply(acknowledgment: wrongAck)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        // Verified ack (lowercase hex matching uppercase metadata) retires the Watch copy
        let goodAck = TransferAcknowledgment(
            chunkID: meta.id,
            sessionID: meta.sessionID,
            status: .acknowledged,
            acknowledgedAt: Date(),
            verifiedSHA256Hex: sha256Hex(bytes).lowercased(),
            storedByteCount: bytes.count
        )
        try await service.apply(acknowledgment: goodAck)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(await service.chunksAwaitingAcknowledgment(sessionID: meta.sessionID).isEmpty)
    }

    @Test func watchParksPermanentlyRejectedChunkAfterMaxAttempts() async throws {
        let dir = try makeTempDir("WatchRejectCap")
        let paths = try CapturePaths.makeCustom(root: dir)
        let bytes = Data("rejected-chunk".utf8)
        let meta = makeChunk(data: bytes)

        let chunkDir = paths.chunksDirectory(sessionID: meta.sessionID)
        try FileManager.default.createDirectory(at: chunkDir, withIntermediateDirectories: true)
        try bytes.write(to: paths.url(for: meta))

        let transport = RecordingWatchTransport()
        let service = WatchTransferService(directory: dir, transport: transport)
        try await service.enqueueForTransfer(meta)

        let failAck = TransferAcknowledgment(
            chunkID: meta.id,
            sessionID: meta.sessionID,
            status: .failed,
            acknowledgedAt: Date(),
            verifiedSHA256Hex: "",
            storedByteCount: 0
        )
        for _ in 0..<WatchTransferService.maxAttempts {
            try await service.apply(acknowledgment: failAck)
        }
        let sendsBeforePump = transport.sentChunkIDs.count
        await service.processOutbox()
        #expect(transport.sentChunkIDs.count == sendsBeforePump)
        #expect(FileManager.default.fileExists(atPath: paths.url(for: meta).path))
    }

    @Test func watchActivateReconcilesStrandedManifestedChunksIntoOutbox() async throws {
        let dir = try makeTempDir("WatchReconcile")
        let paths = try CapturePaths.makeCustom(root: dir)
        let bytes = Data("stranded-manifest-chunk".utf8)
        let meta = makeChunk(data: bytes)

        // Write chunk file + capture manifest directly (simulating crash before outbox enqueue)
        let chunkDir = paths.chunksDirectory(sessionID: meta.sessionID)
        try FileManager.default.createDirectory(at: chunkDir, withIntermediateDirectories: true)
        try bytes.write(to: paths.url(for: meta))
        let captureStore = CaptureSessionStore(paths: paths)
        try captureStore.saveManifest(sessionID: meta.sessionID, chunks: [meta])

        let transport = RecordingWatchTransport()
        let service = WatchTransferService(directory: dir, transport: transport)
        #expect(await service.chunksAwaitingAcknowledgment(sessionID: meta.sessionID).isEmpty)

        await service.activate()
        let awaiting = await service.chunksAwaitingAcknowledgment(sessionID: meta.sessionID)
        #expect(awaiting.map(\.id) == [meta.id])
        #expect(transport.sentChunkIDs == [meta.id])
    }
}

// MARK: - Archive Overrides, Deletion, Retention & Arabic Search

@Suite struct ArchiveLifecycleAndSearchTests {
    @Test func userOverridesSurviveReprocessing() async throws {
        let dir = try makeTempDir("ArchiveOverrides")
        let store = SQLiteArchiveStore(directory: dir)
        try await store.prepare()

        let sessionID = UUID()
        let convID = UUID()
        let seg = TranscriptSegment(
            chunkID: UUID(),
            sessionID: sessionID,
            startTime: 0,
            endTime: 5,
            text: "اجتماع المشروع بكرة"
        )
        try await store.upsertTranscriptSegments([seg])
        try await store.upsertConversationGroup(
            ConversationGroup(id: convID, sessionID: sessionID, segmentIDs: [seg.id], isProvisional: false)
        )

        // Initial AI metadata
        try await store.upsertGeneratedMetadata(GeneratedConversationMetadata(
            conversationID: convID,
            title: "عنوان مبدئي",
            summary: "ملخص أول",
            suggestedCategory: "أخرى",
            modelVersion: "v1"
        ))

        // User edits title and category
        try await store.recordUserOverride(UserOverrideRecord(
            conversationID: convID, field: .title, value: "تخطيط إطلاق التطبيق"
        ))
        try await store.recordUserOverride(UserOverrideRecord(
            conversationID: convID, field: .category, value: "عمل"
        ))

        // Reprocessing writes brand-new generated metadata
        try await store.upsertGeneratedMetadata(GeneratedConversationMetadata(
            conversationID: convID,
            title: "عنوان معاد توليده",
            summary: "ملخص محدث بعد إعادة المعالجة",
            suggestedCategory: "شخصي",
            modelVersion: "v2"
        ))

        let effective = try #require(try await store.effectiveMetadata(conversationID: convID))
        #expect(effective.title == "تخطيط إطلاق التطبيق")
        #expect(effective.suggestedCategory == "عمل")
        #expect(effective.summary == "ملخص محدث بعد إعادة المعالجة")
    }

    @Test func retentionExpirationDeletesRawAudioWhilePreservingTranscript() async throws {
        let dir = try makeTempDir("ArchiveRetention")
        let receiver = PhoneReceiveService(directory: dir)
        let store = await receiver.archiveStore
        let oldDate = Date().addingTimeInterval(-10 * 24 * 3600)
        let bytes = Data("old-audio-bytes".utf8)
        let chunk = makeChunk(data: bytes, wallStartedAt: oldDate)
        _ = try await receiver.storeReceivedChunk(data: bytes, metadata: chunk)

        let seg = TranscriptSegment(
            chunkID: chunk.id,
            sessionID: chunk.sessionID,
            startTime: 0,
            endTime: 10,
            wallStartTime: oldDate,
            text: "نحتاج نراجع خطة الربع القادم"
        )
        let convID = UUID()
        try await store.upsertTranscriptSegments([seg])
        try await store.upsertConversationGroup(
            ConversationGroup(id: convID, sessionID: chunk.sessionID, segmentIDs: [seg.id], isProvisional: false)
        )

        #expect(try await store.audioAvailability(conversationID: convID) == .available)
        let expiredCount = try await store.enforceRetention(
            RetentionPolicy(keepAudioDays: 7, deleteAudioAfterTranscription: false),
            now: Date().addingTimeInterval(10 * 24 * 3600)
        )
        #expect(expiredCount == 1)
        #expect(try await store.audioAvailability(conversationID: convID) == .expired)
        #expect(try await store.audioFileURL(chunkID: chunk.id) == nil)

        // Transcript remains intact and searchable
        let segments = try await store.transcriptSegments(conversationID: convID)
        #expect(segments.map(\.text) == ["نحتاج نراجع خطة الربع القادم"])
    }

    @Test func arabicAndEnglishSearchNormalizesDiacriticsAlefTaMarbutaAndCase() async throws {
        let dir = try makeTempDir("ArchiveSearch")
        let store = SQLiteArchiveStore(directory: dir)
        try await store.prepare()

        let sessionID = UUID()
        let seg = TranscriptSegment(
            chunkID: UUID(),
            sessionID: sessionID,
            startTime: 0,
            endTime: 8,
            text: "اجتِماع الإطلاق مع فريق Backend في الرّياض يوم الأربعاء"
        )
        try await store.upsertTranscriptSegments([seg])

        // Query without diacritics / normalized alef matches diacritized text
        let arabicHits = try await store.searchTranscripts(query: "اجتماع الاطلاق الرياض", limit: 10)
        #expect(arabicHits.map(\.segment.id) == [seg.id])

        // Case-insensitive English code-switched word matches
        let englishHits = try await store.searchTranscripts(query: "backend", limit: 10)
        #expect(englishHits.map(\.segment.id) == [seg.id])

        // Ta marbuta ↔ ha normalization
        #expect(TranscriptNormalizer.normalize("مكتبة") == TranscriptNormalizer.normalize("مكتبه"))
        #expect(TranscriptNormalizer.normalize("أحمد") == TranscriptNormalizer.normalize("احمد"))
        #expect(TranscriptNormalizer.normalize("مُستشفى") == TranscriptNormalizer.normalize("مستشفي"))
    }
}
