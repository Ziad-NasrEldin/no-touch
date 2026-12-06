import Foundation

// MARK: - User-facing copy for contract types
//
// Raw enum values (`audioSessionInterrupted`, `modelNotReady`, …) are storage
// and diagnostics vocabulary. Anything shown in the UI goes through these
// helpers so people never see camelCase identifiers.

extension SessionState {
    /// Short, capitalized state name for display.
    public var displayName: String {
        switch self {
        case .idle: return "Ready"
        case .recording: return "Recording"
        case .paused: return "Paused"
        case .interrupted: return "Interrupted"
        case .stopped: return "Stopped"
        }
    }
}

extension FailureReason {
    public var displayTitle: String {
        switch self {
        case .microphoneDenied: return "Microphone access is off"
        case .lowStorage: return "Storage is almost full"
        case .lowBattery: return "Battery is low"
        case .audioSessionInterrupted: return "Recording was interrupted"
        case .unrecoverableTermination: return "The app closed while recording"
        case .unknown: return "Recording stopped"
        }
    }
}

extension RecorderError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notImplemented:
            return "This feature isn't available on this device."
        case .invalidState(let state):
            return "That action isn't available while recording is \(state.displayName.lowercased())."
        case .microphoneDenied:
            return "Microphone access is off. Turn it on in Settings to record."
        case .lowStorage:
            return "There isn't enough free storage. Free up some space and try again."
        case .integrityMismatch:
            return "An audio clip was damaged during transfer and couldn't be used."
        case .modelNotReady:
            return "The speech and text models aren't installed yet."
        case .storageFailure:
            return "The app couldn't save to its storage. Try again, or restart the app."
        case .notFound:
            return "The audio clip couldn't be found. It may have been deleted."
        }
    }
}

/// A friendly title + explanation for an error that was stored as a raw
/// string (e.g. `AnalysisJob.lastError`, which persists `String(describing:)`).
public struct FriendlyError: Sendable, Equatable {
    public let title: String
    public let message: String
    /// Original text, kept for a "Technical details" disclosure.
    public let technicalDetail: String?

    public init(title: String, message: String, technicalDetail: String? = nil) {
        self.title = title
        self.message = message
        self.technicalDetail = technicalDetail
    }

    /// Maps a stored raw error string to plain language. Unknown strings get
    /// a generic message; the raw text is kept only as technical detail.
    public static func from(raw: String) -> FriendlyError {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = trimmed.lowercased()
        func make(_ title: String, _ message: String) -> FriendlyError {
            FriendlyError(title: title, message: message, technicalDetail: trimmed.isEmpty ? nil : trimmed)
        }

        if key.contains("modelnotready") {
            return make("Models not installed",
                        "Install the speech and text models on the Status tab, then tap Process now.")
        }
        if key.contains("audiodecodingfailed") {
            return make("Couldn't read an audio clip",
                        "One clip couldn't be decoded, usually because it is empty or was cut off. Other clips are not affected.")
        }
        if key.contains("inputexceedsbound") {
            return make("Clip too long to process",
                        "This clip is longer than the speech model can handle at once and was skipped.")
        }
        if key.contains("ungroundedoutput") {
            return make("Summary couldn't be verified",
                        "The text model produced a result that didn't match the transcript, so it was discarded. It will try again later.")
        }
        if key.contains("verificationfailed") || key.contains("integritymismatch") {
            return make("Download or file check failed",
                        "A file didn't pass its integrity check. Retry and it will be downloaded or transferred again.")
        }
        if key.contains("unsupportedinstallmethod") || key.contains("invalidmodeldescriptor") {
            return make("Model unavailable",
                        "This version of the app can't install that model. Update No Touch from the App Store.")
        }
        if key.contains("lowstorage") || key.contains("no space") || key.contains("nospace") {
            return make("Storage is almost full",
                        "Free up space on this iPhone, then retry.")
        }
        if key.contains("notfound") || key.contains("no such file") || key.contains("file-missing") {
            return make("Audio clip missing",
                        "The clip for this job was deleted or never finished saving, so it was skipped.")
        }
        if key.contains("storagefailure") {
            return make("Couldn't save results",
                        "The app couldn't write to its storage. Retry, or restart the app if it keeps happening.")
        }
        if key.contains("notimplemented") {
            return make("Not supported on this device",
                        "This step isn't available on this device.")
        }
        if key == "cancelled" || key.contains("cancellationerror") {
            return make("Processing was paused",
                        "Processing stopped before finishing, for example when the app went to the background. It will resume automatically.")
        }
        if key.contains("timed out") || key.contains("timeout") || key.contains("network") || key.contains("offline") || key.contains("nsurlerrordomain") {
            return make("Connection problem",
                        "Check your internet connection, ideally Wi-Fi, and try again.")
        }
        if key.contains("ack-") || key.contains("manifest-reconcile") {
            return make("Transfer from Apple Watch delayed",
                        "Some clips haven't arrived from Apple Watch yet. Keep both devices nearby and they'll sync automatically.")
        }
        return make("Something went wrong",
                    "This step couldn't finish. Retry, and if it keeps failing, restart the app.")
    }
}
