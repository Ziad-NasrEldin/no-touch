import Foundation
import RecorderContracts

public enum TranscriptPresentation {
    public struct Turn: Identifiable, Sendable {
        public let id: UUID
        public let key: VoiceKey?
        public let time: Date?
        public fileprivate(set) var text: String
    }

    public static func turns(_ segments: [TranscriptSegment]) -> [Turn] {
        var out: [Turn] = []
        var lastKey: String?
        for seg in segments where seg.hasVisibleText {
            let key = "\(seg.chunkID)-\(seg.speakerID.map(String.init) ?? "?")"
            if key == lastKey, !out.isEmpty {
                out[out.count - 1].text += " " + seg.text
            } else {
                out.append(Turn(id: seg.id, key: seg.speakerID.map { VoiceKey(seg.chunkID, $0) }, time: seg.wallStartTime, text: seg.text))
            }
            lastKey = key
        }
        return out
    }

    public static func identities(_ segments: [TranscriptSegment], matches: [VoiceKey: VoiceMatch]) -> [VoiceKey: Int] {
        var result = [VoiceKey: Int]()
        var known = [UUID: Int]()
        var next = 0
        for segment in segments where segment.hasVisibleText {
            guard let speaker = segment.speakerID else { continue }
            let key = VoiceKey(segment.chunkID, speaker)
            guard result[key] == nil else { continue }
            if let person = matches[key]?.person, let index = known[person] {
                result[key] = index
            } else {
                result[key] = next
                if let person = matches[key]?.person { known[person] = next }
                next += 1
            }
        }
        return result
    }
}
