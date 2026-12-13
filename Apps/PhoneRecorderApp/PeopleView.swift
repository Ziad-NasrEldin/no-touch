import SwiftUI
import PhoneStorage
import RecorderContracts

@MainActor
final class VoiceDirectory: ObservableObject {
    static let shared = VoiceDirectory()
    @Published private(set) var people: [VoiceProfile] = []
    @Published var failure: String?
    private var revisit: Task<Void, Never>?
    private let store: SQLiteArchiveStore?
    #if DEBUG
    private var seed: Task<Void, Error>?
    #endif

    private init() {
        #if DEBUG
        if UIFixtures.isEnabled {
            let archive = SQLiteArchiveStore(directory: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString))
            store = archive
            seed = Task { try await UIFixtures.seedVoices(archive) }
            return
        }
        #endif
        store = PhoneRecorderModel.shared.coordinator?.voiceStore
    }

    func refresh() async {
        do {
            #if DEBUG
            try await seed?.value
            #endif
            guard let store else { throw RecorderError.storageFailure }
            people = try await store.voiceProfiles()
        } catch { failure = "Couldn’t load your voice profiles." }
    }

    func matches(_ chunks: Set<UUID>) async -> [VoiceKey: VoiceMatch] {
        do { return try await store?.voiceMatches(chunks: chunks) ?? [:] }
        catch { failure = "Couldn’t load speaker names."; return [:] }
    }

    func update(_ action: @escaping (SQLiteArchiveStore) async throws -> Void, rematch: Bool = false) {
        Task {
            guard let store else { failure = "The archive is unavailable."; return }
            do {
                failure = nil
                try await action(store)
                await refresh()
                if rematch {
                    revisit?.cancel()
                    revisit = Task(priority: .background) {
                        do {
                            try await store.revisitVoices()
                            await refresh()
                        } catch is CancellationError { }
                        catch { failure = "Couldn’t update earlier transcripts." }
                    }
                }
            } catch { failure = "Couldn’t save your changes." }
        }
    }
}

struct PeopleView: View {
    @ObservedObject private var voices = VoiceDirectory.shared
    @State private var deleting: VoiceProfile?
    @State private var editing: VoiceProfile?
    @State private var name = ""

    var body: some View {
        List {
            Section {
                if voices.people.isEmpty {
                    Text("Tap a speaker in a transcript to save their name.").foregroundStyle(.secondary)
                }
                ForEach(voices.people) { person in
                    HStack(spacing: 12) {
                        Image(systemName: person.isMe ? "person.crop.circle.fill" : "person.crop.circle")
                            .font(.title).foregroundStyle(.tint)
                        VStack(alignment: .leading) {
                            Text(person.name).font(.headline)
                            Text(person.samples.count == 1 ? "1 sample" : "\(person.samples.count) samples")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            name = person.name
                            editing = person
                        } label: { Image(systemName: "pencil").frame(width: 40, height: 44) }
                        .accessibilityLabel("Rename \(person.name)")
                        Button(role: .destructive) { deleting = person } label: {
                            Image(systemName: "trash").frame(width: 40, height: 44)
                        }.accessibilityLabel("Delete \(person.name)")
                    }.buttonStyle(.borderless)
                }
            } footer: {
                Text("Voice matching happens on this device. Voice profiles stay here unless you export all data.")
            }
            Section { VoiceScanRow(model: .shared) }
            if let failure = voices.failure { Text(failure).foregroundStyle(.red) }
        }
        .readableContentWidth()
        .navigationTitle("People")
        .task { await voices.refresh() }
        .alert("Rename person", isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } }),
               presenting: editing) { person in
            TextField("Name", text: $name)
            Button("Save") {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                voices.update { try await $0.renameVoice(person.id, name: trimmed) }
            }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete \(deleting?.name ?? "person")?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { person in
            Button("Delete", role: .destructive) { voices.update { try await $0.deleteVoice(person.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This removes their voice data and name from transcripts. The recordings and words stay intact.")
        }
    }
}

struct VoicePicker: View {
    @ObservedObject private var voices = VoiceDirectory.shared
    @Environment(\.dismiss) private var dismiss
    let key: VoiceKey
    let match: VoiceMatch?
    @State private var name = ""
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button { choose(.me) } label: { Label("This is me", systemImage: "person.crop.circle.fill") }
                }
                if let match, let person = voices.people.first(where: { $0.id == match.person }) {
                    Section(match.suggested ? "\(person.name)? \(match.score)%" : person.name) {
                        if match.suggested {
                            Button("Confirm \(person.name)") { choose(.confirm(person.id)) }
                        }
                        Button("Not this person", role: .destructive) { choose(.reject(person.id)) }
                    }
                }
                Section("Choose someone else") {
                    ForEach(voices.people.filter { !$0.isMe && $0.id != match?.person }) { person in
                        Button(person.name) { choose(.existing(person.id)) }
                    }
                    HStack {
                        TextField("New name", text: $name).textContentType(.name)
                        Button("Save") { choose(.new(trimmed)) }.disabled(trimmed.isEmpty)
                    }
                }
                NavigationLink("Manage people") { PeopleView() }
            }
            .navigationTitle("Who’s speaking?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }

    private func choose(_ choice: VoiceChoice) {
        voices.update({ try await $0.labelVoice(key, as: choice) }, rematch: true)
        dismiss()
    }
}

struct VoiceScanRow: View {
    @ObservedObject var model: PhoneRecorderModel
    @State private var confirming = false
    @State private var count = 0

    private let explanation = "Run speech and speaker models again on saved audio to recognize people you’ve named. New transcripts and summaries may differ slightly."

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch model.voiceScan {
            case let .scanning(completed, total):
                Text("Scanning older recordings · \(completed) of \(total)")
                    .font(.headline).monospacedDigit()
                ProgressView(value: Double(completed), total: Double(total))
                HStack {
                    Text(model.speakerModelsReady ? "Keep the app open to continue." : "Install speaker labels in Status to continue.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    Button(role: .destructive) { model.changeScan(starting: nil) } label: {
                        Text("Cancel").frame(minHeight: 44)
                    }
                        .buttonStyle(.borderless)
                }
            case let .done(scanned, skipped, retryable):
                Label("Older recordings scanned · \(scanned) \(scanned == 1 ? "clip" : "clips"), \(skipped) skipped",
                      systemImage: "checkmark.circle")
                if retryable > 0 { scanAction(retryable) }
            case let .ready(eligible, missing):
                scanAction(eligible)
                if missing > 0 {
                    Text(missing == 1 ? "1 clip can’t be scanned because its audio was deleted." :
                         "\(missing) clips can’t be scanned because their audio was deleted.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            case nil:
                if model.scanError == nil { ProgressView("Checking older recordings…") }
            }
            if let error = model.scanError { Text(error).font(.footnote).foregroundStyle(.red) }
        }
        .padding(.vertical, 4)
        .fixedSize(horizontal: false, vertical: true)
        .task { await model.refreshScan() }
        .alert("Scan \(count) \(count == 1 ? "clip" : "clips") from older recordings?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Scan") { model.changeScan(starting: count) }
        } message: {
            Text(explanation)
        }
    }

    @ViewBuilder private func scanAction(_ eligible: Int) -> some View {
        if eligible == 0 {
            Label("Nothing to scan", systemImage: "checkmark.circle").foregroundStyle(.secondary)
        } else if !model.speakerModelsReady {
            Label("Scan older recordings", systemImage: "waveform.badge.magnifyingglass")
                .foregroundStyle(.secondary)
            Text("Go to Status → Install speaker labels before scanning.")
                .font(.footnote).foregroundStyle(.secondary)
        } else {
            Button {
                count = eligible
                confirming = true
            } label: {
                HStack {
                    Label("Scan older recordings", systemImage: "waveform.badge.magnifyingglass")
                    Spacer()
                    Text(eligible == 1 ? "1 clip" : "\(eligible) clips").foregroundStyle(Color.secondary)
                }
                .frame(minHeight: 36)
                .contentShape(Rectangle())
            }.buttonStyle(.borderless)
            Text(explanation).font(.footnote).foregroundStyle(.secondary)
        }
    }
}
