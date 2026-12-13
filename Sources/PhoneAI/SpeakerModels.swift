import Foundation

#if canImport(SpeakerKit)
import SpeakerKit
#endif

/// On-device speaker-separation (diarization) models. They live next to the
/// installed speech model and are downloaded only by an explicit user install
/// action; inference never touches the network.
public enum SpeakerModels {
    private static let completeMarker = ".install-complete"

    /// `<speech model parent>/speakerkit` — the path the speech engine reads.
    public static func directory(forSpeechInstall speechDirectory: URL) -> URL {
        speechDirectory.deletingLastPathComponent().appendingPathComponent("speakerkit", isDirectory: true)
    }

    public static func isInstalled(forSpeechInstall speechDirectory: URL) -> Bool {
        let marker = directory(forSpeechInstall: speechDirectory).appendingPathComponent(completeMarker)
        return FileManager.default.fileExists(atPath: marker.path)
    }

    /// Downloads the models. Safe to call again after a failure.
    public static func install(forSpeechInstall speechDirectory: URL) async throws {
        #if canImport(SpeakerKit)
        let base = directory(forSpeechInstall: speechDirectory)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let kit = try await SpeakerKit(PyannoteConfig(
            downloadBase: base.path,
            download: true,
            load: false,
            verbose: false,
            logLevel: .error
        ))
        _ = kit
        FileManager.default.createFile(
            atPath: base.appendingPathComponent(completeMarker).path,
            contents: Data()
        )
        #else
        throw PhoneAIError.unsupportedInstallMethod("SpeakerKit is not linked in this build")
        #endif
    }
}
