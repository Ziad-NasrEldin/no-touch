#if DEBUG
import Foundation
import PhoneStorage
import RecorderContracts

/// DEBUG-only sample library for visual review of layouts on Simulator.
/// Enabled with the launch argument `-NoTouchUIFixtures YES`; Release and
/// TestFlight builds do not contain this file's code.
enum UIFixtures {
    // -NoTouchUIFixtures YES -NoTouchScanDemo eligible|scanning|done|empty|missing|status
    static var scanDemo: String? { UserDefaults.standard.string(forKey: "NoTouchScanDemo") }
    static var scanStatus: VoiceScanStatus {
        switch scanDemo {
        case "scanning", "status": .scanning(completed: 12, total: 42)
        case "done": .done(scanned: 40, skipped: 2, retryable: 0)
        case "empty": .ready(eligible: 0, missing: 0)
        default: .ready(eligible: 42, missing: 2)
        }
    }

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: "NoTouchUIFixtures")
    }

    @MainActor static func seedVoices(_ archive: SQLiteArchiveStore) async throws {
        let choices: [VoiceChoice] = [.me, .new("Ahmad"), .new("Sarah"), .new("مريم")]
        for (index, choice) in choices.enumerated() {
            let chunk = UUID()
            var vector = [Float](repeating: 0, count: 6)
            vector[index] = 1
            let segment = TranscriptSegment(chunkID: chunk, sessionID: UUID(), startTime: 0,
                endTime: 1, text: "Sample", speakerID: 0, speakerEmbedding: vector)
            try await archive.upsertTranscriptSegments([segment])
            try await archive.labelVoice(VoiceKey(chunk, 0), as: choice)
        }
        for recording in cachedDays.flatMap(\.recordings) {
            try await archive.upsertTranscriptSegments(recording.segments)
        }
    }

    private struct Line {
        let speaker: Int
        let offset: TimeInterval
        let text: String
    }

    private static func segments(start: Date, chunk: UUID, session: UUID, lines: [Line]) -> [TranscriptSegment] {
        lines.map { line in
            TranscriptSegment(
                chunkID: chunk,
                sessionID: session,
                startTime: line.offset,
                endTime: line.offset + 8,
                wallStartTime: start.addingTimeInterval(line.offset),
                text: line.text,
                speakerID: line.speaker,
                speakerEmbedding: line.speaker == 0 ? [1,0,0,0,0,0] :
                    line.speaker == 1 ? [0,0.751,0,0,0.660,0] : [0,0,0,0,0,1]
            )
        }
    }

    /// Built once so IDs stay stable across library reloads.
    @MainActor static let cachedDays: [DaySection] = days()

    private static func days(now: Date = Date()) -> [DaySection] {
        let calendar = Calendar.current
        let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now)) ?? now
        let earlier = calendar.date(byAdding: .day, value: -2, to: calendar.startOfDay(for: now)) ?? now
        let session = UUID()

        func at(_ day: Date, _ hour: Int, _ minute: Int) -> Date {
            calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day
        }

        // Standup (yesterday 09:30)
        let standupStart = at(yesterday, 9, 30)
        let standupChunk = UUID()
        let standupSegments = segments(start: standupStart, chunk: standupChunk, session: session, lines: [
            Line(speaker: 0, offset: 0, text: "صباح الخير يا شباب، خلونا نبدأ الـ standup بسرعة."),
            Line(speaker: 1, offset: 14, text: "أمس خلصت الـ onboarding screens، باقي بس الـ review."),
            Line(speaker: 0, offset: 31, text: "تمام، وش وضع الـ release؟ نقدر نطلع build جديد اليوم؟"),
            Line(speaker: 2, offset: 52, text: "إن شاء الله، بس نحتاج نختبر على الـ iPad قبل."),
            Line(speaker: 1, offset: 70, text: "Okay, I'll take the iPad testing after lunch."),
        ])

        // Lunch call (yesterday 13:05)
        let lunchStart = at(yesterday, 13, 5)
        let lunchChunk = UUID()
        let lunchSegments = segments(start: lunchStart, chunk: lunchChunk, session: session, lines: [
            Line(speaker: 0, offset: 0, text: "هلا والله، وش رايك نتغدى في المكان الجديد اللي في العليا؟"),
            Line(speaker: 1, offset: 12, text: "يا ليت، بس بعد الساعة وحدة عشان عندي meeting."),
            Line(speaker: 0, offset: 25, text: "خلاص اتفقنا، أحجز لنا طاولة."),
        ])

        // Untitled, untranscribed walk (yesterday 17:40)
        let walkStart = at(yesterday, 17, 40)

        // Planning (two days ago 11:00)
        let planningStart = at(earlier, 11, 0)
        let planningChunk = UUID()
        let planningSegments = segments(start: planningStart, chunk: planningChunk, session: session, lines: [
            Line(speaker: 0, offset: 0, text: "نبي نرتب الـ roadmap للربع الجاي."),
            Line(speaker: 1, offset: 18, text: "أهم شي الـ offline transcription يكون أسرع على الأجهزة القديمة."),
            Line(speaker: 0, offset: 40, text: "Agreed. Let's put performance first, then the export improvements."),
            Line(speaker: 2, offset: 61, text: "وأنا أشتغل على الـ iPad layout بالتوازي."),
        ])

        let standup = RecordingItem(
            id: standupChunk, sessionID: session, chunkIDs: [standupChunk],
            startedAt: standupStart, endedAt: standupStart.addingTimeInterval(18 * 60),
            duration: 18 * 60, speechSeconds: 15 * 60,
            transcript: standupSegments.map(\.text).joined(separator: " "),
            segments: standupSegments,
            title: "Daily standup", summary: "The team reviewed progress on onboarding and agreed to test on iPad before shipping a new build today.",
            category: "Work"
        )
        let lunch = RecordingItem(
            id: lunchChunk, sessionID: session, chunkIDs: [lunchChunk],
            startedAt: lunchStart, endedAt: lunchStart.addingTimeInterval(4 * 60),
            duration: 4 * 60, speechSeconds: 3 * 60,
            transcript: lunchSegments.map(\.text).joined(separator: " "),
            segments: lunchSegments,
            title: "Lunch plans", summary: "Agreed to try the new restaurant in Olaya after a 1 PM meeting; a table will be booked.",
            category: "Personal"
        )
        let walk = RecordingItem(
            id: UUID(), sessionID: session, chunkIDs: [UUID(), UUID(), UUID()],
            startedAt: walkStart, endedAt: walkStart.addingTimeInterval(3 * 60),
            duration: 3 * 60, speechSeconds: nil, transcript: nil, segments: [],
            title: nil, summary: nil, category: nil
        )
        let planning = RecordingItem(
            id: planningChunk, sessionID: session, chunkIDs: [planningChunk],
            startedAt: planningStart, endedAt: planningStart.addingTimeInterval(42 * 60),
            duration: 42 * 60, speechSeconds: 35 * 60,
            transcript: planningSegments.map(\.text).joined(separator: " "),
            segments: planningSegments,
            title: "Quarterly roadmap", summary: "Prioritized faster offline transcription on older devices, followed by export improvements; iPad layout work runs in parallel.",
            category: "Work"
        )

        func conversation(from recording: RecordingItem) -> ConversationItem {
            ConversationItem(
                id: UUID(), startedAt: recording.startedAt, endedAt: recording.endedAt,
                title: recording.title, summary: recording.summary, category: recording.category,
                isProvisional: false, transcript: recording.transcript ?? "",
                segments: recording.segments, chunkIDs: recording.chunkIDs, duration: recording.duration
            )
        }

        return [
            DaySection(id: yesterday, recordings: [walk, lunch, standup], conversations: [conversation(from: lunch), conversation(from: standup)]),
            DaySection(id: earlier, recordings: [planning], conversations: [conversation(from: planning)]),
        ]
    }
}
#endif
