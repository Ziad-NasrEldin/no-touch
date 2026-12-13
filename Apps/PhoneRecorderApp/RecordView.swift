import SwiftUI
import UIKit
import RecorderContracts
import PhoneIntegration

/// iPhone-local day recording controls mirroring the Apple Watch capture UI:
/// Start day / Pause / Resume / Stop, truthful session state, chunk counts,
/// microphone permission state, failure reasons, and interruption gaps.
struct RecordView: View {
    @ObservedObject var model: PhoneRecorderModel
    @ObservedObject var live: LiveRecordingStatus
    @Environment(\.openURL) private var openURL
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var isRegular: Bool { sizeClass == .regular }

    private var session: RecordingSession? { model.phoneSession }
    private var state: SessionState { session?.state ?? .idle }
    private var gaps: [InterruptionInterval] { session?.interruptionIntervals ?? [] }
    private var isMicrophoneDenied: Bool {
        model.microphonePermission == .denied || session?.failureReason == .microphoneDenied
    }

    var body: some View {
        List {
            if isMicrophoneDenied {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Microphone access is off", systemImage: "mic.slash.fill")
                            .font(.headline)
                            .foregroundStyle(.red)
                        Text("No Touch needs the microphone to record on this \(DeviceNaming.current). Turn on Microphone in Settings, then come back to start your day.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                openURL(url)
                            }
                        } label: {
                            Label("Open Settings", systemImage: "gear")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(.vertical, 4)
                }
            }

            if live.isLive && live.source == .watch && state != .recording {
                Section {
                    Label("Your Apple Watch is recording right now.", systemImage: "applewatch.radiowaves.left.and.right")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                statusHeader
                controls
            } footer: {
                Text(DeviceNaming.isPad
                     ? "Records on this iPad in 1-minute clips, then transcribes and organizes them on device. Recording continues while your iPad is locked."
                     : "Records on this iPhone in 1-minute clips. They're transcribed and organized just like Apple Watch recordings. Recording continues while your iPhone is locked.")
            }

            if let failure = session?.failureReason {
                Section("What happened") {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(Self.failureTitle(failure), systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange)
                        Text(Self.failureDetail(failure))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            }

            if let error = model.phoneCaptureError {
                Section("Problem") {
                    Label(error, systemImage: "exclamationmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            Section("Session") {
                LabeledContent("Status", value: state.displayName)
                LabeledContent("Clips recorded", value: "\(model.phoneFinalizedCount)")
                LabeledContent("Saved to library", value: "\(model.phoneArchivedCount)")
                if model.phonePendingIngestCount > 0 {
                    LabeledContent("Waiting to save", value: "\(model.phonePendingIngestCount)")
                }
                LabeledContent("Interruption gaps", value: "\(gaps.count)")
                if let confirmed = session?.lastConfirmedCaptureAt {
                    LabeledContent("Last audio saved") {
                        Text(confirmed, style: .relative) + Text(" ago")
                    }
                }
                if let started = session?.startedAt {
                    LabeledContent("Started", value: started.formatted(date: .abbreviated, time: .shortened))
                }
                if let stopped = session?.stoppedAt {
                    LabeledContent("Stopped", value: stopped.formatted(date: .abbreviated, time: .shortened))
                }
            }

            if !gaps.isEmpty {
                Section {
                    ForEach(Array(gaps.enumerated().reversed()), id: \.offset) { _, gap in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(Self.failureTitle(gap.reason))
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                if let endedAt = gap.endedAt {
                                    Text(RecordingsView.duration(endedAt.timeIntervalSince(gap.beganAt)))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.orange)
                                } else {
                                    Text("Ongoing")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.orange)
                                }
                            }
                            Text(Self.gapWindow(gap))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("Interruption gaps")
                } footer: {
                    Text("Gaps are times when no audio was recorded. They don't mean it was quiet.")
                }
            }
        }
        .readableContentWidth(680)
        .navigationTitle("Record")
        .refreshable {
            await model.refreshPhoneCaptureState()
        }
        .task {
            await model.refreshPhoneCaptureState()
        }
    }

    // MARK: - Subviews

    private var statusHeader: some View {
        HStack(spacing: isRegular ? 20 : 14) {
            ZStack {
                Circle()
                    .fill(stateColor.opacity(0.2))
                    .frame(width: isRegular ? 72 : 48, height: isRegular ? 72 : 48)
                Image(systemName: stateSymbol)
                    .font(isRegular ? .title : .title3)
                    .foregroundStyle(stateColor)
                    .symbolEffect(.pulse, isActive: state == .recording)
            }

            VStack(alignment: .leading, spacing: isRegular ? 5 : 3) {
                Text(stateTitle)
                    .font((isRegular ? Font.title : .title3).weight(.semibold))
                    .foregroundStyle(stateColor)
                Text(subtitleText)
                    .font(isRegular ? .subheadline : .caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if state == .recording, let start = session?.startedAt {
                Text(timerInterval: start...Date.distantFuture, countsDown: false)
                    .font((isRegular ? Font.largeTitle : .title3).weight(.semibold).monospacedDigit())
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: isRegular ? 180 : 96, alignment: .trailing)
            }
        }
        .padding(.vertical, isRegular ? 14 : 6)
    }

    @ViewBuilder
    private var controls: some View {
        switch state {
        case .idle, .stopped:
            Button {
                model.startPhoneRecording()
            } label: {
                HStack {
                    if model.phoneCaptureBusy {
                        ProgressView().padding(.trailing, 4)
                    }
                    Label("Start day", systemImage: "record.circle")
                        .font(.headline)
                        .foregroundStyle(.white)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, isRegular ? 12 : 6)
            }
            .buttonStyle(.borderedProminent)
            .tint(.green)
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(model.phoneCaptureBusy)
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))

        case .recording:
            HStack(spacing: 12) {
                Button {
                    model.pausePhoneRecording()
                } label: {
                    Label("Pause", systemImage: "pause.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, isRegular ? 12 : 6)
                }
                .buttonStyle(.bordered)
                .keyboardShortcut("p", modifiers: [.command, .shift])

                Button(role: .destructive) {
                    model.stopPhoneRecording()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, isRegular ? 12 : 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .keyboardShortcut("s", modifiers: [.command, .shift])
            }
            .disabled(model.phoneCaptureBusy)
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))

        case .paused, .interrupted:
            HStack(spacing: 12) {
                Button {
                    model.resumePhoneRecording()
                } label: {
                    Label("Resume", systemImage: "play.fill")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, isRegular ? 12 : 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .keyboardShortcut("r", modifiers: [.command, .shift])

                Button(role: .destructive) {
                    model.stopPhoneRecording()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, isRegular ? 12 : 6)
                }
                .buttonStyle(.bordered)
                .keyboardShortcut("s", modifiers: [.command, .shift])
            }
            .disabled(model.phoneCaptureBusy)
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        }
    }

    // MARK: - Formatting

    private var stateTitle: String {
        switch state {
        case .idle: return "Ready to record"
        case .recording: return "Recording"
        case .paused: return "Paused"
        case .interrupted: return "Interrupted"
        case .stopped: return "Stopped"
        }
    }

    private var subtitleText: String {
        let gapSuffix = gaps.isEmpty ? "" : " · \(gaps.count) \(gaps.count == 1 ? "gap" : "gaps")"
        switch state {
        case .idle:
            return "Microphone is off"
        case .recording:
            return "\(model.phoneFinalizedCount) \(model.phoneFinalizedCount == 1 ? "clip" : "clips") saved\(gapSuffix)"
        case .paused:
            return "Microphone paused · \(model.phoneFinalizedCount) \(model.phoneFinalizedCount == 1 ? "clip" : "clips") saved\(gapSuffix)"
        case .interrupted:
            return "Recording interrupted · Tap Resume to continue"
        case .stopped:
            return "Day ended · \(model.phoneFinalizedCount) \(model.phoneFinalizedCount == 1 ? "clip" : "clips") saved\(gapSuffix)"
        }
    }

    private var stateSymbol: String {
        switch state {
        case .idle: return "mic"
        case .recording: return "mic.fill"
        case .paused: return "pause.fill"
        case .interrupted: return "exclamationmark.triangle.fill"
        case .stopped: return "stop.fill"
        }
    }

    private var stateColor: Color {
        switch state {
        case .recording: return .red
        case .interrupted: return .orange
        case .paused: return .yellow
        case .idle, .stopped: return .secondary
        }
    }

    private static func failureTitle(_ reason: FailureReason) -> String {
        reason.displayTitle
    }

    private static func failureDetail(_ reason: FailureReason) -> String {
        switch reason {
        case .microphoneDenied:
            return "Turn on Microphone access in Settings, then tap Resume or Start day."
        case .lowStorage:
            return "Free up some storage on this \(DeviceNaming.current), then tap Resume."
        case .lowBattery:
            return "Charge your \(DeviceNaming.current), then tap Resume."
        case .audioSessionInterrupted:
            return "A call, another app, or an alert used the microphone. Tap Resume to keep recording."
        case .unrecoverableTermination:
            return "The app closed unexpectedly while recording. Everything recorded up to that point was saved. Tap Resume to continue your day."
        case .unknown:
            return "Recording stopped unexpectedly. Tap Resume to continue."
        }
    }

    private static func gapWindow(_ gap: InterruptionInterval) -> String {
        let start = gap.beganAt.formatted(date: .omitted, time: .standard)
        if let end = gap.endedAt {
            return "\(start) – \(end.formatted(date: .omitted, time: .standard))"
        }
        return "Since \(start)"
    }
}
