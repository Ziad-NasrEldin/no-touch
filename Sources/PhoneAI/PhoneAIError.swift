import Foundation

/// PhoneAI-internal failures that don't map onto the frozen `RecorderError`
/// vocabulary. Contract-semantic failures (`modelNotReady`,
/// `integrityMismatch`, `lowStorage`, `storageFailure`, `notFound`,
/// `notImplemented`) still surface as `RecorderError`.
public enum PhoneAIError: Error, Sendable, Equatable {
    /// The model descriptor has no usable install method or is malformed.
    case invalidModelDescriptor(String)
    /// No downloader is compiled in for the descriptor's install method
    /// (e.g. WhisperKit/MLX package not yet registered on the target).
    case unsupportedInstallMethod(String)
    /// The audio file could not be decoded to PCM for the engine.
    case audioDecodingFailed(String)
    /// The input file exceeds the configured processing bound.
    case inputExceedsBound(String)
    /// The engine produced output that could not be grounded in the input.
    case ungroundedOutput(String)
    /// Downloaded bytes did not match the declared expectations.
    case verificationFailed(String)
}

extension PhoneAIError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidModelDescriptor, .unsupportedInstallMethod:
            return "This model can't be installed by this version of the app. Update No Touch and try again."
        case .audioDecodingFailed:
            return "An audio clip couldn't be read. It may be empty or incomplete."
        case .inputExceedsBound:
            return "This clip is too long to process."
        case .ungroundedOutput:
            return "The text model's result didn't match the transcript and was discarded."
        case .verificationFailed:
            return "The downloaded model didn't pass its integrity check. Try installing again."
        }
    }
}
