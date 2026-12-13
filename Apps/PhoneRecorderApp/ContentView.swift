import PhoneAI
import PhoneStorage
import SwiftUI
import RecorderContracts
import PhoneIntegration

/// Pipeline status, model installation, and manual processing controls.
struct ContentView: View {
    @ObservedObject var model: PhoneRecorderModel
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HowItWorksStep(number: 1, text: DeviceNaming.isPad
                                   ? "This iPad records in short clips and saves them on device."
                                   : "Your Apple Watch or iPhone records in short clips and saves them on this iPhone.")
                    HowItWorksStep(number: 2, text: "The speech model turns each clip into text.")
                    HowItWorksStep(number: 3, text: "The text model groups the text into conversations and adds a title, summary, and category.")
                    Text("Install the models once over Wi-Fi, then tap Process now. After that, processing runs automatically. Everything stays on your device.")
                        .foregroundStyle(.secondary)
                }
                .font(.footnote)
                .padding(.vertical, 2)
            } header: {
                Text("How it works")
            }

            Section {
                ModelStatusRow(
                    title: "Speech model",
                    info: .speech,
                    state: model.speechReadiness,
                    progress: model.speechProgress,
                    downloadedBytes: model.speechDownloadedBytes,
                    expectedBytes: model.speechExpectedBytes,
                    failureReason: model.speechFailureReason
                )

                ModelStatusRow(
                    title: "Text model",
                    info: .text,
                    state: model.textReadiness,
                    progress: model.textProgress,
                    downloadedBytes: model.textDownloadedBytes,
                    expectedBytes: model.textExpectedBytes,
                    failureReason: model.textFailureReason
                )
                LabeledContent {
                    Text(model.speakerModelsReady ? "Ready" : "Not installed")
                        .foregroundStyle(model.speakerModelsReady ? .green : .secondary)
                } label: {
                    ModelTitle(title: "Speaker labels", info: .speakers)
                }
            } header: {
                Text("Models")
            }

            Section("Library") {
                if sizeClass == .regular {
                    LibraryStatsGrid(model: model)
                        .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))
                } else {
                    LabeledContent("Recording sessions", value: "\(model.sessionCount)")
                    LabeledContent("Audio clips", value: "\(model.chunkCount)")
                    LabeledContent("Conversations", value: "\(model.groupCount)")
                    LabeledContent("Waiting to process", value: "\(model.queuedJobs)")
                    if model.failedJobs > 0 {
                        LabeledContent("Couldn't process") {
                            Text("\(model.failedJobs)").foregroundStyle(.orange)
                        }
                    }
                }
            }

            Section("Actions") {
                Button {
                    model.installModels()
                } label: {
                    HStack {
                        if model.isInstalling {
                            ProgressView()
                                .padding(.trailing, 4)
                            Text(model.installStage ?? "Downloading models…")
                        } else if model.allModelsReady {
                            Label("Models installed", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        } else if model.speechReadiness == .failed || model.textReadiness == .failed {
                            Label("Retry model download", systemImage: "arrow.clockwise.circle")
                        } else {
                            Label(model.speechReadiness == .ready && model.textReadiness == .ready
                                  ? "Install speaker labels"
                                  : "Install models", systemImage: "arrow.down.circle")
                        }
                        Spacer()
                    }
                }
                .disabled(model.isInstalling)

                if model.isInstalling {
                    Button(role: .destructive) {
                        model.cancelInstall()
                    } label: {
                        Label("Cancel download", systemImage: "xmark.circle")
                    }
                }

                if !model.scanInProgress || model.pendingTranscriptions + model.pendingSummaries + model.failedJobs > 0 {
                    ProcessNowButton(model: model)
                }
                VoiceScanRow(model: model)

                if !model.isProcessing, !model.analysisActivity.isActive,
                   let status = model.statusMessage, !status.isEmpty {
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("pipeline-status-message")
                }
            }

            Section {
                NavigationLink {
                    PeopleView()
                } label: {
                    Label("People", systemImage: "person.2")
                }
                NavigationLink {
                    ExportDataView(model: model)
                } label: {
                    Label("Export all data", systemImage: "square.and.arrow.up.on.square")
                }
            } header: {
                Text("Your data")
            } footer: {
                Text("Save or share your recordings and transcripts as one .zip file or as separate files.")
            }

            Section {
                Link(destination: URL(string: "https://ziad-nasreldin.github.io/no-touch/privacy.html")!) {
                    Label("Privacy policy", systemImage: "hand.raised")
                }
            }

            if model.lastError != nil || model.recentJobError != nil {
                Section {
                    if let error = model.lastError {
                        Label {
                            Text(error)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                        }
                        .font(.footnote)
                    }
                    if let jobError = model.recentJobError {
                        ProblemRow(error: jobError, failedCount: model.failedJobs)
                        if model.failedJobs > 0 {
                            Button {
                                model.retryFailedJobs()
                            } label: {
                                HStack {
                                    if model.isRetryingFailedJobs {
                                        ProgressView().padding(.trailing, 4)
                                    }
                                    Label(
                                        model.failedJobs == 1 ? "Try again" : "Try all \(model.failedJobs) again",
                                        systemImage: "arrow.clockwise"
                                    )
                                }
                            }
                            .disabled(model.isRetryingFailedJobs || model.isProcessing)
                        }
                    }
                } header: {
                    Text("Problems")
                }
            }
        }
        .readableContentWidth()
        .navigationTitle("No Touch")
        .refreshable { await model.refresh() }
        .task { await model.refresh() }
    }
}

/// iPad: library counts as a row of tiles instead of a long label list.
private struct LibraryStatsGrid: View {
    @ObservedObject var model: PhoneRecorderModel

    private var tiles: [(String, Int, String, Color)] {
        var items: [(String, Int, String, Color)] = [
            ("Sessions", model.sessionCount, "calendar", .blue),
            ("Audio clips", model.chunkCount, "waveform", .teal),
            ("Conversations", model.groupCount, "bubble.left.and.bubble.right.fill", .purple),
            ("Waiting", model.queuedJobs, "hourglass", .gray),
        ]
        if model.failedJobs > 0 {
            items.append(("Couldn't process", model.failedJobs, "exclamationmark.triangle.fill", .orange))
        }
        return items
    }

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 12)], spacing: 12) {
            ForEach(tiles, id: \.0) { title, value, symbol, color in
                VStack(alignment: .leading, spacing: 6) {
                    Image(systemName: symbol)
                        .font(.headline)
                        .foregroundStyle(color)
                        .frame(height: 22)
                    Text("\(value)")
                        .font(.title.weight(.semibold).monospacedDigit())
                        .contentTransition(.numericText())
                    Text(title)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .accessibilityElement(children: .combine)
            }
        }
    }
}

private struct HowItWorksStep: View {
    let number: Int
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number).")
                .fontWeight(.semibold)
                .monospacedDigit()
            Text(text)
        }
    }
}

/// Plain-language explanation of the most recent processing failure, with
/// the raw error tucked behind a disclosure for support requests.
private struct ProblemRow: View {
    let error: FriendlyError
    let failedCount: Int
    @State private var showsDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(error.title).font(.subheadline.weight(.semibold))
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            Text(error.message)
                .font(.footnote)
                .foregroundStyle(.secondary)
            if failedCount > 1 {
                Text("\(failedCount) items couldn't be processed. This is the most recent problem.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let detail = error.technicalDetail {
                DisclosureGroup("Technical details", isExpanded: $showsDetails) {
                    Text(detail)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.caption)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct ModelStatusRow: View {
    let title: String
    let info: ModelInfo
    let state: ModelReadinessState
    let progress: Double
    let downloadedBytes: Int64
    let expectedBytes: Int64?
    let failureReason: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent {
                HStack(spacing: 6) {
                    if state == .verifying || (state == .downloading && progress <= 0) {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(statusText)
                        .foregroundStyle(statusColor)
                }
            } label: {
                ModelTitle(title: title, info: info)
            }
            if state == .downloading && progress > 0 {
                ProgressView(value: min(max(progress, 0), 1))
                if let byteSummary {
                    Text(byteSummary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            if state == .failed, let failureReason, !failureReason.isEmpty {
                Text(failureReason)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private var statusText: String {
        switch state {
        case .downloading where progress > 0:
            return "Downloading (\(Int((progress * 100).rounded()))%)"
        default:
            return PhoneRecorderModel.readinessLabel(state)
        }
    }

    private var statusColor: Color {
        switch state {
        case .ready: return .green
        case .failed: return .red
        case .downloading, .verifying: return .accentColor
        case .notInstalled: return .secondary
        }
    }

    @MainActor
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    private var byteSummary: String? {
        guard downloadedBytes > 0 else { return nil }
        let done = Self.byteFormatter.string(fromByteCount: downloadedBytes)
        if let expectedBytes, expectedBytes > 0 {
            let total = Self.byteFormatter.string(fromByteCount: expectedBytes)
            return "\(done) / \(total)"
        }
        return done
    }
}

// MARK: - Export all data

enum DataExportContent: String, CaseIterable, Identifiable {
    case everything
    case transcriptsOnly
    case audioOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .everything: return "Recordings and transcripts"
        case .transcriptsOnly: return "Transcripts only"
        case .audioOnly: return "Recordings only"
        }
    }

    var includesAudio: Bool { self != .transcriptsOnly }
    var includesText: Bool { self != .audioOnly }
}

enum DataExportFormat: String, CaseIterable, Identifiable {
    case zip
    case separate

    var id: String { rawValue }

    var title: String {
        switch self {
        case .zip: return "Single .zip file"
        case .separate: return "Separate files"
        }
    }
}

struct ExportShare: Identifiable {
    let id = UUID()
    let urls: [URL]
}

/// Builds an export folder from the archive (merged audio per recording,
/// readable transcripts, conversation notes, and a JSON file with all
/// structured data), then hands it to the share sheet as a zip or as files.
@MainActor
final class DataExportController: ObservableObject {
    @Published private(set) var isExporting = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var stage = ""
    @Published var share: ExportShare?
    @Published var errorMessage: String?
    @Published private(set) var resultNote: String?

    private var task: Task<Void, Never>?

    static var exportRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("DataExports", isDirectory: true)
    }

    func start(content: DataExportContent, format: DataExportFormat, coordinator: SessionCoordinator?) {
        guard !isExporting else { return }
        guard let coordinator else {
            errorMessage = PhoneRecorderModel.storageUnavailableMessage
            return
        }
        isExporting = true
        progress = 0
        resultNote = nil
        stage = "Gathering your recordings…"
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isExporting = false
                self.task = nil
            }
            do {
                let urls = try await self.build(content: content, format: format, coordinator: coordinator)
                try Task.checkCancellation()
                self.share = ExportShare(urls: urls)
            } catch is CancellationError {
                self.resultNote = "Export cancelled."
            } catch {
                self.errorMessage = "Your data couldn't be exported. \(error.localizedDescription)"
            }
        }
    }

    func cancel() {
        task?.cancel()
    }

    // MARK: Building

    private func build(
        content: DataExportContent,
        format: DataExportFormat,
        coordinator: SessionCoordinator
    ) async throws -> [URL] {
        let fm = FileManager.default
        try? fm.removeItem(at: Self.exportRoot)

        let library = RecordingsLibrary()
        await library.load(from: coordinator)
        try Task.checkCancellation()

        let days = library.days.sorted { $0.id < $1.id }
        let recordings = days.flatMap { $0.recordings.sorted { $0.startedAt < $1.startedAt } }
        let conversations = days.flatMap {
            $0.conversations.sorted { ($0.startedAt ?? .distantPast) < ($1.startedAt ?? .distantPast) }
        }
        let profiles = content == .everything ? try await coordinator.voiceStore.voiceProfiles() : nil
        guard !recordings.isEmpty || !conversations.isEmpty || profiles?.isEmpty == false else {
            throw DataExportError.nothingToExport
        }

        let exportName = "No Touch Export \(Self.stamp(Date(), format: "yyyy-MM-dd HH.mm"))"
        let folder = Self.exportRoot.appendingPathComponent(exportName, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        var files: [URL] = []
        var usedNames = Set<String>()
        var audioPathByRecording: [UUID: String] = [:]
        var skippedAudio = 0

        func uniqueURL(in subfolder: String, base: String, ext: String) throws -> URL {
            let dir = folder.appendingPathComponent(subfolder, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            var name = "\(base).\(ext)"
            var counter = 2
            while usedNames.contains(name.lowercased()) {
                name = "\(base) (\(counter)).\(ext)"
                counter += 1
            }
            usedNames.insert(name.lowercased())
            return dir.appendingPathComponent(name)
        }

        let audioSteps = content.includesAudio ? recordings.count : 0
        let totalSteps = Double(max(1, audioSteps + 1))
        var completedSteps = 0.0

        if content.includesAudio {
            for (index, recording) in recordings.enumerated() {
                try Task.checkCancellation()
                stage = "Preparing audio \(index + 1) of \(recordings.count)…"
                let url = try uniqueURL(
                    in: "Audio",
                    base: Self.baseName(title: recording.title, startedAt: recording.startedAt),
                    ext: "m4a"
                )
                do {
                    try await RecordingExporter.writeAudio(
                        chunkIDs: recording.chunkIDs,
                        to: url,
                        coordinator: coordinator
                    )
                    files.append(url)
                    audioPathByRecording[recording.id] = "Audio/\(url.lastPathComponent)"
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // A missing or damaged clip shouldn't block the rest.
                    skippedAudio += 1
                    try? fm.removeItem(at: url)
                }
                completedSteps += 1
                progress = completedSteps / totalSteps
            }
        }

        try Task.checkCancellation()
        stage = "Writing transcripts…"

        var names = [VoiceKey: String]()
        if let profiles {
            let ids = Set(recordings.flatMap(\.chunkIDs) + conversations.flatMap { $0.segments.map(\.chunkID) })
            let matches = try await coordinator.voiceStore.voiceMatches(chunks: ids)
            for (key, match) in matches where !match.suggested {
                names[key] = profiles.first { $0.id == match.person }?.name
            }
        }
        if content.includesText {
            for recording in recordings where recording.transcript != nil || recording.summary != nil {
                let url = try uniqueURL(
                    in: "Transcripts",
                    base: Self.baseName(title: recording.title, startedAt: recording.startedAt),
                    ext: "txt"
                )
                try Self.transcriptText(for: recording, names: names).write(to: url, atomically: true, encoding: .utf8)
                files.append(url)
            }
            for conversation in conversations {
                let url = try uniqueURL(
                    in: "Conversations",
                    base: Self.baseName(title: conversation.title ?? "Conversation", startedAt: conversation.startedAt),
                    ext: "md"
                )
                try Self.conversationMarkdown(for: conversation, names: names).write(to: url, atomically: true, encoding: .utf8)
                files.append(url)
            }
        }

        let document = ExportDocument(
            app: "No Touch",
            exportedAt: Date(),
            voiceProfiles: profiles,
            recordings: recordings.map { recording in
                ExportDocument.Recording(
                    id: recording.id,
                    startedAt: recording.startedAt,
                    endedAt: recording.endedAt,
                    durationSeconds: recording.duration.rounded(),
                    title: recording.title,
                    summary: content.includesText ? recording.summary : nil,
                    category: recording.category,
                    audioFile: audioPathByRecording[recording.id],
                    transcript: content.includesText ? recording.transcript : nil,
                    segments: content.includesText ? recording.segments.map { ExportDocument.Segment($0, names: names) } : []
                )
            },
            conversations: content.includesText ? conversations.map { conversation in
                ExportDocument.Conversation(
                    id: conversation.id,
                    startedAt: conversation.startedAt,
                    endedAt: conversation.endedAt,
                    durationSeconds: conversation.duration.rounded(),
                    title: conversation.title,
                    summary: conversation.summary,
                    category: conversation.category,
                    transcript: conversation.transcript,
                    segments: conversation.segments.map { ExportDocument.Segment($0, names: names) }
                )
            } : []
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let jsonURL = folder.appendingPathComponent("No Touch Data.json")
        try encoder.encode(document).write(to: jsonURL, options: .atomic)
        files.append(jsonURL)

        let readmeURL = folder.appendingPathComponent("Read Me.txt")
        try Self.readme(content: content).write(to: readmeURL, atomically: true, encoding: .utf8)

        try Task.checkCancellation()
        progress = 1

        if skippedAudio > 0 {
            resultNote = "\(skippedAudio) \(skippedAudio == 1 ? "recording was" : "recordings were") skipped because the audio is no longer available."
        }

        switch format {
        case .separate:
            return files
        case .zip:
            stage = "Creating .zip file…"
            let zipURL = Self.exportRoot.appendingPathComponent("\(exportName).zip")
            try await Task.detached(priority: .userInitiated) {
                try Self.zip(folder: folder, to: zipURL)
            }.value
            return [zipURL]
        }
    }

    nonisolated private static func zip(folder: URL, to destination: URL) throws {
        var coordinatorError: NSError?
        var copyError: Error?
        // `.forUploading` makes the system produce a zip of the directory.
        NSFileCoordinator().coordinate(readingItemAt: folder, options: [.forUploading], error: &coordinatorError) { zipped in
            do {
                try FileManager.default.copyItem(at: zipped, to: destination)
            } catch {
                copyError = error
            }
        }
        if let error = coordinatorError ?? copyError { throw error }
    }

    // MARK: Formatting

    private static func stamp(_ date: Date, format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter.string(from: date)
    }

    private static func baseName(title: String?, startedAt: Date?) -> String {
        var base = startedAt.map { stamp($0, format: "yyyy-MM-dd HH.mm.ss") } ?? "Undated"
        let cleaned = (title ?? "")
            .components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>\n\r"))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty {
            base += " - \(String(cleaned.prefix(60)))"
        }
        return base
    }

    private static func timeRange(_ start: Date?, _ end: Date?) -> String {
        guard let start else { return "Unknown time" }
        var text = start.formatted(date: .complete, time: .shortened)
        if let end {
            text += " – \(end.formatted(date: .omitted, time: .shortened))"
        }
        return text
    }

    private static func transcriptLines(_ segments: [TranscriptSegment], names: [VoiceKey: String]) -> [String] {
        var lines: [String] = []
        var lastKey: String?
        for segment in segments {
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let key = "\(segment.chunkID)-\(segment.speakerID.map(String.init) ?? "?")"
            if key == lastKey, !lines.isEmpty {
                lines[lines.count - 1] += " " + text
            } else {
                var prefix = ""
                if let time = segment.wallStartTime {
                    prefix += "[\(time.formatted(date: .omitted, time: .standard))] "
                }
                if let speaker = segment.speakerID {
                    prefix += (names[VoiceKey(segment.chunkID, speaker)] ?? "Speaker \(speaker + 1)") + ": "
                }
                lines.append(prefix + text)
            }
            lastKey = key
        }
        return lines
    }

    private static func transcriptText(for recording: RecordingItem, names: [VoiceKey: String]) -> String {
        var out = [recording.displayTitle]
        out.append("\(timeRange(recording.startedAt, recording.endedAt)) · \(RecordingsView.duration(recording.duration))")
        if let category = recording.category { out.append("Category: \(category)") }
        if let summary = recording.summary {
            out += ["", "Summary", summary]
        }
        out += ["", "Transcript"]
        let lines = transcriptLines(recording.segments, names: names)
        out += lines.isEmpty ? [recording.transcript ?? "Not transcribed yet."] : lines
        return out.joined(separator: "\n") + "\n"
    }

    private static func conversationMarkdown(for conversation: ConversationItem, names: [VoiceKey: String]) -> String {
        var out = ["# \(conversation.displayTitle)", ""]
        out.append("**When:** \(timeRange(conversation.startedAt, conversation.endedAt))  ")
        out.append("**Length:** \(RecordingsView.duration(conversation.duration))  ")
        if let category = conversation.category { out.append("**Category:** \(category)  ") }
        out += ["", "## Summary", "", conversation.summary ?? "No summary yet.", "", "## Transcript", ""]
        let lines = transcriptLines(conversation.segments, names: names)
        if lines.isEmpty {
            out.append(conversation.transcript.isEmpty ? "Not transcribed yet." : conversation.transcript)
        } else {
            for line in lines { out += [line, ""] }
        }
        return out.joined(separator: "\n") + "\n"
    }

    private static func readme(content: DataExportContent) -> String {
        var lines = [
            "No Touch export",
            "Created \(Date().formatted(date: .complete, time: .shortened))",
            "",
            "Contents:",
        ]
        if content.includesAudio {
            lines.append("- Audio: one .m4a file per recording.")
        }
        if content.includesText {
            lines.append("- Transcripts: one .txt file per recording, with timestamps and speakers.")
            lines.append("- Conversations: one .md file per conversation, with its title, summary, and transcript.")
        }
        if content == .everything { lines.append("- Saved voice profiles and samples are included in the JSON file.") }
        lines.append("- No Touch Data.json: all of the above as structured data.")
        lines.append("")
        lines.append("File names start with the date and time the recording began.")
        return lines.joined(separator: "\n") + "\n"
    }
}

enum DataExportError: LocalizedError {
    case nothingToExport

    var errorDescription: String? {
        switch self {
        case .nothingToExport: return "There are no recordings to export yet."
        }
    }
}

private struct ExportDocument: Encodable {
    struct Segment: Encodable {
        let startedAt: Date?
        let speaker: Int?
        let speakerName: String?
        let chunkID: UUID
        let text: String

        init(_ segment: TranscriptSegment, names: [VoiceKey: String]) {
            chunkID = segment.chunkID
            speakerName = segment.speakerID.flatMap { names[VoiceKey(segment.chunkID, $0)] }
            startedAt = segment.wallStartTime
            speaker = segment.speakerID.map { $0 + 1 }
            text = segment.text
        }
    }

    struct Recording: Encodable {
        let id: UUID
        let startedAt: Date
        let endedAt: Date
        let durationSeconds: Double
        let title: String?
        let summary: String?
        let category: String?
        let audioFile: String?
        let transcript: String?
        let segments: [Segment]
    }

    struct Conversation: Encodable {
        let id: UUID
        let startedAt: Date?
        let endedAt: Date?
        let durationSeconds: Double
        let title: String?
        let summary: String?
        let category: String?
        let transcript: String
        let segments: [Segment]
    }

    let app: String
    let exportedAt: Date
    let voiceProfiles: [VoiceProfile]?
    let recordings: [Recording]
    let conversations: [Conversation]
}

struct ExportDataView: View {
    @ObservedObject var model: PhoneRecorderModel
    @StateObject private var exporter = DataExportController()
    @State private var content: DataExportContent = .everything
    @State private var format: DataExportFormat = .zip

    var body: some View {
        Form {
            Section("What to export") {
                Picker("What to export", selection: $content) {
                    ForEach(DataExportContent.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                if content == .everything {
                    Text("Includes saved names and voice samples in the JSON file. Only share it with people you trust.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }

            Section {
                Picker("Format", selection: $format) {
                    ForEach(DataExportFormat.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } header: {
                Text("Format")
            } footer: {
                Text(format == .zip
                     ? "One file with folders for audio, transcripts, and conversations, plus a JSON file with all your data. Easy to save to Files or send to a computer."
                     : "Each recording and transcript as its own file, so you can save or share only what you need.")
            }

            Section {
                if exporter.isExporting {
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(value: exporter.progress)
                        Text(exporter.stage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                    Button("Cancel export", role: .destructive) {
                        exporter.cancel()
                    }
                } else {
                    Button {
                        exporter.start(content: content, format: format, coordinator: model.coordinator)
                    } label: {
                        Label("Export", systemImage: "square.and.arrow.up")
                    }
                }
                if let note = exporter.resultNote {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text("The export is created on this \(DeviceNaming.current). Nothing is uploaded unless you choose to share it.")
            }
        }
        .readableContentWidth()
        .navigationTitle("Export data")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $exporter.share) { share in
            ActivityShareSheet(items: share.urls)
                .presentationDetents([.medium, .large])
                .ignoresSafeArea()
        }
        .alert(
            "Export failed",
            isPresented: Binding(
                get: { exporter.errorMessage != nil },
                set: { if !$0 { exporter.errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exporter.errorMessage ?? "")
        }
        .onDisappear { exporter.cancel() }
    }
}

// MARK: - Processing status

/// "Process now" button that turns into a live description of what the
/// on-device pipeline is doing, for manual and automatic passes alike.
struct ProcessNowButton: View {
    @ObservedObject var model: PhoneRecorderModel
    /// The "Everything is processed" state belongs on Status; a recording's
    /// own detail screen shows the button only when that item still needs work.
    var showsAllProcessed = true

    private var isBusy: Bool { model.isProcessing || model.analysisActivity.isActive }

    private var pendingTotal: Int { model.pendingTranscriptions + model.pendingSummaries }

    /// Nothing left to do: models ready, recordings exist, no queued or failed work.
    private var isAllProcessed: Bool {
        model.speechReadiness == .ready
            && model.chunkCount > 0
            && pendingTotal == 0
            && model.failedJobs == 0
    }

    private var pendingSummary: String? {
        var parts: [String] = []
        let clips = model.pendingTranscriptions
        let summaries = model.pendingSummaries
        if clips > 0 { parts.append("\(clips) \(clips == 1 ? "clip" : "clips") to transcribe") }
        if summaries > 0 { parts.append("\(summaries) \(summaries == 1 ? "summary" : "summaries") to write") }
        if model.failedJobs > 0 {
            parts.append("\(model.failedJobs) couldn't be processed")
        }
        if parts.isEmpty {
            return model.chunkCount == 0 ? "No recordings yet." : nil
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Group {
            if isBusy {
                // Not a disabled button: disabled styling would wash out the
                // status text the user needs to read.
                ProcessingActivityView(activity: model.analysisActivity)
            } else if showsAllProcessed, isAllProcessed {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.title3)
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Everything is processed")
                        Text(model.chunkCount == 1
                             ? "Your recording is transcribed and summarized."
                             : "All \(model.chunkCount) clips are transcribed and summarized.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("pipeline-all-processed")
            } else {
                Button {
                    model.processNow()
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "sparkles")
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Process now")
                            if let pendingSummary {
                                Text(pendingSummary)
                                    .font(.footnote)
                                    // Explicit color: .secondary inside a
                                    // button label would take the tint.
                                    .foregroundStyle(Color(.secondaryLabel))
                            }
                        }
                        Spacer(minLength: 0)
                        if pendingTotal > 0 {
                            Text("\(pendingTotal)")
                                .font(.footnote.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.orange))
                                .accessibilityHidden(true)
                        }
                    }
                }
                .disabled(model.isInstalling)
            }
        }
        .animation(.default, value: model.analysisActivity)
    }
}

struct ProcessingActivityView: View {
    let activity: AnalysisActivity

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ProgressView()
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .foregroundStyle(.primary)
                if let detail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let fraction {
                    ProgressView(value: fraction)
                        .padding(.top, 2)
                }
                if let since = activity.preparingSince {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text("Running for \(Self.elapsed(from: since, to: context.date))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("pipeline-activity")
    }

    private var title: String {
        switch activity.preparing {
        case .speech(firstOnThisDevice: true):
            return "Getting the speech model ready"
        case .speech(firstOnThisDevice: false):
            return "Loading the speech model"
        case .text:
            return "Loading the text model"
        case .none:
            break
        }
        switch activity.phase {
        case .idle:
            return "Checking for new recordings…"
        case .transcribing(let current, let total):
            return total > 1 ? "Transcribing clip \(current) of \(total)" : "Transcribing"
        case .organizing:
            return "Grouping into conversations"
        case .summarizing(let current, let total):
            return total > 1 ? "Writing summary \(current) of \(total)" : "Writing title and summary"
        }
    }

    private var detail: String? {
        switch activity.preparing {
        case .speech(firstOnThisDevice: true):
            return "This is the first time on this \(DeviceNaming.current), so the model is being optimized for its chip. It can take several minutes; after that, recordings start right away. Keep No Touch open."
        case .speech(firstOnThisDevice: false), .text:
            return "This usually takes a few seconds."
        case .none:
            break
        }
        switch activity.phase {
        case .idle: return nil
        case .transcribing: return "Turning speech into text on this \(DeviceNaming.current)."
        case .organizing: return "Splitting the day into separate conversations."
        case .summarizing: return "Writing titles and summaries on this \(DeviceNaming.current)."
        }
    }

    private var fraction: Double? {
        guard activity.preparing == .none else { return nil }
        switch activity.phase {
        case .transcribing(let current, let total) where total > 1,
             .summarizing(let current, let total) where total > 1:
            return Double(current - 1) / Double(total)
        default:
            return nil
        }
    }

    private static func elapsed(from start: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

// MARK: - Model info

/// What each on-device model does and which model it is, shown from the
/// info button beside its row on Status.
struct ModelInfo: Identifiable {
    let id: String
    let title: String
    let symbol: String
    let purpose: String
    let whyNeeded: String
    let modelName: String
    let engine: String
    let downloadSize: String?

    private static func size(_ bytes: Int64?) -> String? {
        guard let bytes else { return nil }
        return "About " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static let speech = ModelInfo(
        id: "speech",
        title: "Speech model",
        symbol: "waveform",
        purpose: "Turns each recording into text, in Arabic and English exactly as spoken. It never translates.",
        whyNeeded: "Required. Without it nothing is transcribed, and the text model and speaker labels have nothing to work with.",
        modelName: PhoneAIModelCatalog.whisperLargeV3Turbo.displayName,
        engine: "WhisperKit by Argmax, on the Neural Engine",
        downloadSize: size(PhoneAIModelCatalog.whisperLargeV3Turbo.expectedBytes)
    )

    static let text = ModelInfo(
        id: "text",
        title: "Text model",
        symbol: "text.bubble",
        purpose: "Reads your transcripts, splits the day into separate conversations, and writes a title, summary, and category for each.",
        whyNeeded: "Needed for conversations, titles, and summaries. Without it you still get raw transcripts.",
        modelName: PhoneAIModelCatalog.qwen3_1_7b_4bit.displayName,
        engine: "MLX, on the GPU",
        downloadSize: size(PhoneAIModelCatalog.qwen3_1_7b_4bit.expectedBytes)
    )

    static let speakers = ModelInfo(
        id: "speakers",
        title: "Speaker labels",
        symbol: "person.2.wave.2",
        purpose: "Tells voices apart so transcripts show who said what: Speaker 1, Speaker 2, and so on.",
        whyNeeded: "Optional. Without it, every line is labelled just \"Speaker\". Tap a speaker to teach the app their name on this device.",
        modelName: "pyannote speaker segmentation and voice embedding",
        engine: "SpeakerKit by Argmax, on device",
        downloadSize: nil
    )
}

/// Row title with an info button that opens a popover about the model.
private struct ModelTitle: View {
    let title: String
    let info: ModelInfo
    @State private var showingInfo = false

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
            Button {
                showingInfo = true
            } label: {
                Image(systemName: "info.circle")
                    .foregroundStyle(Color.accentColor)
                    .imageScale(.medium)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("About the \(title.lowercased())")
            .popover(isPresented: $showingInfo) {
                ModelInfoCard(info: info)
                    .presentationCompactAdaptation(.popover)
            }
        }
    }
}

private struct ModelInfoCard: View {
    let info: ModelInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(info.title, systemImage: info.symbol)
                .font(.headline)
            Text(info.purpose)
                .fixedSize(horizontal: false, vertical: true)
            Text(info.whyNeeded)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                detail("Model", info.modelName)
                detail("Runs with", info.engine)
                if let size = info.downloadSize {
                    detail("Download", size)
                }
            }
            Label("Runs entirely on this \(DeviceNaming.current). Your audio and text never leave it.", systemImage: "lock.fill")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(idealWidth: 360, maxWidth: 380)
    }

    private func detail(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
