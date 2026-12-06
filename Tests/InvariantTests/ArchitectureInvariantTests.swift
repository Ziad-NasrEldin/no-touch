import Foundation
import Testing
import PhoneAI
import RecorderContracts

/// Executable architectural, packaging, entitlement, and safety invariants.
@Suite struct ArchitectureInvariantTests {
    private static var repoRoot: URL {
        // Tests/InvariantTests/ArchitectureInvariantTests.swift -> repo root
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func readText(_ relativePath: String) throws -> String {
        let url = Self.repoRoot.appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func readPlist(_ relativePath: String) throws -> [String: Any] {
        let url = Self.repoRoot.appendingPathComponent(relativePath)
        let data = try Data(contentsOf: url)
        let raw = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try #require(raw as? [String: Any])
    }

    // MARK: - Module & platform boundaries

    @Test func watchAndSharedTargetsNeverDependOnPhoneAIOrStorage() throws {
        let manifest = try readText("Package.swift")
        // Verify RecorderContracts, AudioCapture, and WatchCapture target blocks
        // do not reference PhoneAI, PhoneStorage, WhisperKit, SpeakerKit, or MLX.
        let forbidden = ["PhoneAI", "PhoneStorage", "PhoneIntegration", "WhisperKit", "SpeakerKit", "MLXLLM", "MLXLMCommon"]
        for targetName in ["RecorderContracts", "AudioCapture", "WatchCapture"] {
            let pattern = #"\.target\(\s*name:\s*"\#(targetName)"[^)]*\)"#
            let regex = try NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators])
            let range = NSRange(manifest.startIndex..., in: manifest)
            let match = try #require(regex.firstMatch(in: manifest, range: range), "Missing target \(targetName)")
            let block = String(manifest[try #require(Range(match.range, in: manifest))])
            for dep in forbidden {
                #expect(!block.contains(dep), "Target \(targetName) must never depend on \(dep)")
            }
        }
    }

    // MARK: - Entitlements, Info.plist, Privacy manifest (Crash audit #1, #3, privacy)

    @Test func phoneAppHasIncreasedMemoryEntitlement() throws {
        let entitlements = try readPlist("Apps/PhoneRecorderApp/PhoneRecorderApp.entitlements")
        #expect(entitlements["com.apple.developer.kernel.increased-memory-limit"] as? Bool == true)

        let pbxproj = try readText("WatchRecorder.xcodeproj/project.pbxproj")
        #expect(pbxproj.contains("PhoneRecorderApp.entitlements"))
        #expect(pbxproj.contains("CODE_SIGN_ENTITLEMENTS"))
    }

    @Test func phoneInfoPlistDeclaresBackgroundAudioProcessingAndMicUsage() throws {
        let plist = try readPlist("Apps/PhoneRecorderApp/Info.plist")
        let bgModes = try #require(plist["UIBackgroundModes"] as? [String])
        #expect(bgModes.contains("processing"))
        #expect(bgModes.contains("audio"))

        let bgTaskIDs = try #require(plist["BGTaskSchedulerPermittedIdentifiers"] as? [String])
        #expect(bgTaskIDs.contains("com.ziadahmed.WatchRecorder.processing"))

        let micDesc = try #require(plist["NSMicrophoneUsageDescription"] as? String)
        #expect(!micDesc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(plist["NSSupportsLiveActivities"] as? Bool == true)
        #expect(plist["ITSAppUsesNonExemptEncryption"] as? Bool == false)
    }

    @Test func watchInfoPlistUsesAudioBackgroundModeWithoutWorkoutHack() throws {
        let plist = try readPlist("Apps/WatchRecorderApp/Info.plist")
        #expect(plist["WKApplication"] as? Bool == true)

        let bgModes = try #require(plist["UIBackgroundModes"] as? [String])
        #expect(bgModes.contains("audio"))
        #expect(!bgModes.contains("workout-processing"))

        let micDesc = try #require(plist["NSMicrophoneUsageDescription"] as? String)
        #expect(!micDesc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    @Test func privacyManifestDeclaresNoTracking() throws {
        let plist = try readPlist("Apps/Shared/PrivacyInfo.xcprivacy")
        #expect((plist["NSPrivacyTracking"] as? Bool) != true)
        let accessedTypes = try #require(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        #expect(!accessedTypes.isEmpty)
    }

    // MARK: - Xcode project sync

    @Test func allAppSwiftFilesAreRegisteredInXcodeProject() throws {
        let pbxproj = try readText("WatchRecorder.xcodeproj/project.pbxproj")
        let appDirs = [
            "Apps/PhoneRecorderApp",
            "Apps/WatchRecorderApp",
            "Apps/RecorderWidgets",
            "Apps/Shared"
        ]
        for dir in appDirs {
            let url = Self.repoRoot.appendingPathComponent(dir)
            let files = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "swift" }
            for file in files {
                let name = file.lastPathComponent
                #expect(pbxproj.contains(name), "\(dir)/\(name) is missing from WatchRecorder.xcodeproj/project.pbxproj")
            }
        }
    }

    // MARK: - Crash-audit & lifecycle structural guards

    @Test func silentBackgroundKeepAliveIsStrictlyDebugOnly() throws {
        let source = try readText("Apps/PhoneRecorderApp/BackgroundKeepAlive.swift")
        #expect(source.hasPrefix("#if DEBUG"))
        #expect(source.contains("#else"))
        #expect(source.contains("AVAudioEngineConfigurationChange"))
    }

    @Test func phoneAppRegistersBGTaskAndWCSessionInAppDelegateLaunch() throws {
        let source = try readText("Apps/PhoneRecorderApp/PhoneRecorderApp.swift")
        #expect(source.contains("@UIApplicationDelegateAdaptor"))
        #expect(source.contains("didFinishLaunchingWithOptions"))
        #expect(source.contains("activateTransportSynchronously()"))
        #expect(source.contains("scheduler.register()"))
    }

    @Test func backgroundAnalysisExpirationCompletesImmediatelyWithoutPoisoningRunner() throws {
        let source = try readText("Sources/PhoneIntegration/BackgroundAnalysisScheduler.swift")
        #expect(source.contains("completeOnce(false)"))
        #expect(!source.contains("cancelProcessing()"))
    }

    @Test func whisperKitLoadsOfflineOnNeuralEngineAndNeverTranslates() throws {
        let source = try readText("Sources/PhoneAI/WhisperKitIntegration.swift")
        #expect(source.contains("download: false"))
        #expect(source.contains("task: .transcribe"))
        #expect(source.contains("melCompute: .cpuAndNeuralEngine"))
        #expect(source.contains("audioEncoderCompute: .cpuAndNeuralEngine"))
        #expect(source.contains("textDecoderCompute: .cpuAndNeuralEngine"))
    }

    @Test func mlxUnloadGuardsClearCacheBehindLoadedFlag() throws {
        let source = try readText("Sources/PhoneAI/MLXIntegration.swift")
        #expect(source.contains("let wasLoaded = container != nil"))
        #expect(source.contains("if wasLoaded"))
    }

    // MARK: - Model catalog invariants

    @Test func allCatalogModelsAreArabicMultilingualWithStorageHeadroom() throws {
        let all = PhoneAIModelCatalog.speechCandidates + PhoneAIModelCatalog.textIntelligenceCandidates
        #expect(!all.isEmpty)
        for descriptor in all {
            #expect(descriptor.isMultilingualArabicCapable)
            try descriptor.validate()
        }
    }
}
