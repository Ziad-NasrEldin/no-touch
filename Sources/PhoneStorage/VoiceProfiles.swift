import Foundation
import RecorderContracts
import SQLite3

public struct VoiceKey: Codable, Hashable, Sendable, Identifiable {
    public let chunk: UUID
    public let speaker: Int
    public var id: Self { self }
    public init(_ chunk: UUID, _ speaker: Int) {
        self.chunk = chunk
        self.speaker = speaker
    }
    fileprivate var bindings: [SQLiteValue] { [.uuid(chunk), .int(Int64(speaker))] }
}

public struct VoiceProfile: Codable, Sendable, Identifiable {
    public let id: UUID
    public var name: String
    public let isMe: Bool
    public struct Sample: Codable, Sendable {
        public enum Source: String, Codable, Sendable { case userLabeled, userConfirmed, auto }
        public let key: VoiceKey
        public let source: Source
        public let vector: [Float]
    }
    public fileprivate(set) var samples: [Sample] = []

    fileprivate mutating func learn(_ sample: Sample) {
        samples.removeAll { $0.key == sample.key }
        samples.append(sample)
        if samples.count > 20 {
            samples.remove(at: samples.firstIndex { $0.source == .auto } ?? 0)
        }
    }
}

public struct VoiceMatch: Sendable {
    // Uncalibrated cosine similarity × 100, not a measured probability.
    static let floor = 60
    static let automatic = 85
    public let person: UUID
    public let score: Int
    public var suggested: Bool { score < Self.automatic }

    static func similarity(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count else { return 0 }
        var dot = 0.0, aa = 0.0, bb = 0.0
        for i in a.indices {
            let x = Double(a[i]), y = Double(b[i])
            dot += x * y
            aa += x * x
            bb += y * y
        }
        return aa * bb > 0 ? min(100, 100 * dot / sqrt(aa * bb)) : 0
    }
}

public enum VoiceChoice: Sendable {
    case me, new(String), existing(UUID), confirm(UUID), reject(UUID)
}

extension SQLiteArchiveStore {
    func captureVoice(_ key: VoiceKey, vector: [Float]?) throws {
        let valid = vector.flatMap { !$0.isEmpty && $0.allSatisfy(\.isFinite) ? $0 : nil }
        try database.execute("""
            INSERT INTO voices(chunk,speaker,vector) VALUES(?,?,?)
            ON CONFLICT(chunk,speaker) DO UPDATE SET vector=COALESCE(voices.vector, excluded.vector)
            """, key.bindings + [try valid.map { .text(try encode($0)) } ?? .null])
    }

    public func voiceProfiles() throws -> [VoiceProfile] {
        try ensureOpen()
        return try database.query("SELECT profile FROM voice_profiles ORDER BY id") {
            try decode(VoiceProfile.self, from: ArchiveDatabase.text($0, 0))
        }.sorted {
            if $0.isMe != $1.isMe { return $0.isMe }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private func save(_ profile: VoiceProfile) throws {
        try database.execute("INSERT OR REPLACE INTO voice_profiles VALUES(?,?)",
                             [.uuid(profile.id), .text(try encode(profile))])
    }

    public func voiceMatches(chunks: Set<UUID>) throws -> [VoiceKey: VoiceMatch] {
        try ensureOpen()
        var matches = [VoiceKey: VoiceMatch]()
        for chunk in chunks {
            _ = try database.query("SELECT speaker,person,score FROM voices WHERE chunk=? AND person IS NOT NULL",
                                   [.uuid(chunk)]) { row in
                matches[VoiceKey(chunk, Int(sqlite3_column_int64(row, 0)))] = VoiceMatch(
                    person: ArchiveDatabase.uuid(row, 1), score: Int(sqlite3_column_int(row, 2)))
            }
        }
        return matches
    }

    public func renameVoice(_ id: UUID, name: String) throws {
        guard var profile = try voiceProfiles().first(where: { $0.id == id }) else { return }
        profile.name = name
        try save(profile)
    }

    public func deleteVoice(_ id: UUID) throws {
        try ensureOpen()
        try database.inTransaction {
            try database.execute("DELETE FROM voice_profiles WHERE id=?", [.uuid(id)])
            // Remove both enrollment samples and attributed transcript centroids.
            try database.execute("DELETE FROM voices WHERE person=?", [.uuid(id)])
            try database.execute("UPDATE voices SET rejected=NULL WHERE rejected=?", [.uuid(id)])
        }
    }

    public func labelVoice(_ key: VoiceKey, as choice: VoiceChoice) throws {
        try ensureOpen()
        try database.inTransaction {
            guard try database.scalarInt("SELECT COUNT(*) FROM segments WHERE chunk_id=? AND speaker_id=?",
                                         key.bindings) > 0 else { throw RecorderError.storageFailure }
            try captureVoice(key, vector: nil)
            var people = try voiceProfiles()
            let target: UUID?
            var source = VoiceProfile.Sample.Source.userLabeled
            switch choice {
            case .me:
                if let me = people.first(where: \.isMe) { target = me.id }
                else {
                    let me = VoiceProfile(id: UUID(), name: "Me", isMe: true)
                    people.append(me)
                    target = me.id
                }
            case .new(let name):
                let person = VoiceProfile(id: UUID(), name: name, isMe: false)
                people.append(person)
                target = person.id
            case .existing(let id): target = id
            case .confirm(let id):
                target = id
                source = .userConfirmed
            case .reject(let id):
                target = nil
                try database.execute("UPDATE voices SET rejected=? WHERE chunk=? AND speaker=?",
                                     [.uuid(id)] + key.bindings)
            }
            if let target {
                guard people.contains(where: { $0.id == target }) else { throw RecorderError.storageFailure }
                // A manual correction wins over any prior assignment in this clip.
                try database.execute("UPDATE voices SET person=NULL,score=NULL,manual=0 WHERE chunk=? AND person=?",
                                     [.uuid(key.chunk), .uuid(target)])
            }
            let vector = try database.query("SELECT vector FROM voices WHERE chunk=? AND speaker=? AND vector IS NOT NULL",
                                            key.bindings) {
                try decode([Float].self, from: ArchiveDatabase.text($0, 0))
            }.first
            for var person in people {
                let count = person.samples.count
                let selected = person.id == target
                person.samples.removeAll { $0.key == key || (selected && $0.key.chunk == key.chunk) }
                if person.id == target, let vector {
                    person.learn(.init(key: key, source: source, vector: vector))
                }
                if person.id == target || count != person.samples.count { try save(person) }
            }
            try database.execute("""
                UPDATE voices SET person=?,score=100,manual=?,rejected=CASE WHEN ? THEN NULL ELSE rejected END
                WHERE chunk=? AND speaker=?
                """, [.uuid(target), .bool(target != nil), .bool(target != nil)] + key.bindings)
        }
    }

    /// SpeakerKit clusters are unique within a clip. The same person can
    /// legitimately appear in many consecutive clips of a recording.
    func recognize(_ chunk: UUID) throws {
        let people = try voiceProfiles()
        guard !people.isEmpty else { return }
        let rows = try database.query("""
            SELECT speaker,vector,person,manual,rejected FROM voices WHERE chunk=? ORDER BY speaker
            """, [.uuid(chunk)]) { row in
                (key: VoiceKey(chunk, Int(sqlite3_column_int64(row, 0))),
                 vector: try ArchiveDatabase.optionalText(row, 1).map { try decode([Float].self, from: $0) },
                 person: ArchiveDatabase.optionalUUID(row, 2), manual: sqlite3_column_int(row, 3) != 0,
                 rejected: ArchiveDatabase.optionalUUID(row, 4))
            }
        var used = Set(rows.filter(\.manual).compactMap(\.person))
        var candidates: [(VoiceKey, UUID, Double, [Float])] = []
        for row in rows where !row.manual {
            guard let vector = row.vector else { continue }
            for person in people where person.id != row.rejected && !used.contains(person.id) {
                // Cluster numbers can change on a new decode. Compare against
                // explicit enrollment from this clip, never its own auto-match.
                let score = person.samples.lazy.filter { $0.key.chunk != chunk || $0.source != .auto }
                    .map { VoiceMatch.similarity(vector, $0.vector) }.max() ?? 0
                if score >= Double(VoiceMatch.floor) { candidates.append((row.key, person.id, score, vector)) }
            }
        }
        var assigned = Set<VoiceKey>()
        var learned = [UUID: VoiceProfile.Sample]()
        try database.execute("UPDATE voices SET person=NULL,score=NULL WHERE chunk=? AND manual=0 AND person IS NOT NULL",
                             [.uuid(chunk)])
        for (key, id, score, vector) in candidates.sorted(by: { $0.2 > $1.2 }) {
            guard !assigned.contains(key), !used.contains(id) else { continue }
            assigned.insert(key)
            used.insert(id)
            try database.execute("UPDATE voices SET person=?,score=? WHERE chunk=? AND speaker=?",
                                 [.uuid(id), .int(Int64(score))] + key.bindings)
            if score >= Double(VoiceMatch.automatic),
               !people.contains(where: { $0.id == id && $0.samples.contains { $0.key.chunk == chunk && $0.source != .auto } }) {
                learned[id] = .init(key: key, source: .auto, vector: vector)
            }
        }
        for var person in people {
            let previous = person.samples.first { $0.key.chunk == chunk && $0.source == .auto }
            guard previous?.key != learned[person.id]?.key || previous?.vector != learned[person.id]?.vector else { continue }
            person.samples.removeAll { $0.key.chunk == chunk && $0.source == .auto }
            if let sample = learned[person.id] { person.learn(sample) }
            try save(person)
        }
    }

    public func revisitVoices() async throws {
        try ensureOpen()
        let chunks = try database.query("SELECT DISTINCT chunk FROM voices WHERE manual=0 AND vector IS NOT NULL") {
            ArchiveDatabase.uuid($0, 0)
        }
        for chunk in chunks {
            try Task.checkCancellation()
            try database.inTransaction { try recognize(chunk) }
            await Task.yield()
        }
    }
}
