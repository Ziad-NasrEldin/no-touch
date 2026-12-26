import Foundation
import Testing
import PhoneStorage
import RecorderContracts

@Suite struct AnalysisProgressTests {
    @Test func interruptedSixthClipResumesWithoutRepeatingFinishedClips() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let jobs = (0..<24).map { index in
            AnalysisJob(kind: .transcription, chunkID: UUID(),
                        createdAt: Date(timeIntervalSince1970: Double(index)))
        }
        do {
            let store = SQLiteArchiveStore(directory: root)
            for job in jobs { try await store.enqueueAnalysisJob(job) }
            for index in 0..<6 {
                let progress = try await store.analysisProgress(kind: .transcription)
                #expect(progress?.current == index + 1)
                #expect(progress?.total == 24)
                var next = try #require(try await store.nextAnalysisJob(kind: .transcription))
                #expect(next.id == jobs[index].id)
                next.state = .running
                try await store.updateAnalysisJob(next)
                if index == 5 { break }
                next.state = .succeeded
                try await store.finishTranscription(next, segments: [])
            }
        }
        let reopened = SQLiteArchiveStore(directory: root)
        for index in 5..<24 {
            let progress = try await reopened.analysisProgress(kind: .transcription)
            #expect(progress?.current == index + 1)
            #expect(progress?.total == 24)
            var next = try #require(try await reopened.nextAnalysisJob(kind: .transcription))
            #expect(next.id == jobs[index].id)
            next.state = .running
            try await reopened.updateAnalysisJob(next)
            next.state = .succeeded
            try await reopened.finishTranscription(next, segments: [])
        }
        try await reopened.enqueueAnalysisJob(AnalysisJob(kind: .transcription, chunkID: UUID()))
        let fresh = try await reopened.analysisProgress(kind: .transcription)
        #expect(fresh?.current == 1)
        #expect(fresh?.total == 1)
    }

    @Test func deferredSpeakerWorkDoesNotResetClipProgress() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SQLiteArchiveStore(directory: root)
        for _ in 0..<2 {
            try await store.enqueueAnalysisJob(AnalysisJob(kind: .transcription, chunkID: UUID()))
        }
        for index in 1...2 {
            let progress = try await store.analysisProgress(kind: .transcription)
            #expect(progress?.current == index)
            #expect(progress?.total == 2)
            var next = try #require(try await store.nextAnalysisJob(kind: .transcription))
            next.state = .running
            try await store.updateAnalysisJob(next)
            next.state = .queued
            next.lastError = AnalysisJob.speakerRetry
            try await store.finishTranscription(next, segments: [])
        }
        let retry = try await store.analysisProgress(kind: .transcription, needsSpeakers: true)
        #expect(retry?.current == 1)
        #expect(retry?.total == 2)
        try await store.enqueueAnalysisJob(AnalysisJob(kind: .transcription, chunkID: UUID()))
        let newClip = try await store.analysisProgress(kind: .transcription)
        #expect(newClip?.current == 1)
        #expect(newClip?.total == 1)
    }
}
