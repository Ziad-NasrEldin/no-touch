import Foundation
import Testing

/// Contract tests proving that every custom architectural SwiftLint rule in
/// `.swiftlint.yml`, the invariant script `Scripts/check-agent-invariants.sh`,
/// and the tracked Git hooks under `.githooks/` actually accept valid inputs
/// and reject invalid inputs.
@Suite struct LintAndHookContractTests {
    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func runProcess(
        executable: String,
        arguments: [String],
        currentDirectory: URL? = nil
    ) throws -> (exitCode: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let currentDirectory {
            process.currentDirectoryURL = currentDirectory
        }
        var env = ProcessInfo.processInfo.environment
        let extraPaths = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        env["PATH"] = extraPaths + ":" + (env["PATH"] ?? "")
        process.environment = env

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private func resolveSwiftLintPath() -> String? {
        for candidate in ["/opt/homebrew/bin/swiftlint", "/usr/local/bin/swiftlint"] {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private func makeTempFixtureRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftLintContract-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - SwiftLint custom rule contracts (valid passes, all 10 invalid cases fail)

    @Test func swiftLintCustomRulesAcceptValidCodeAndRejectEveryForbiddenPattern() throws {
        let swiftlint = try #require(
            resolveSwiftLintPath(),
            "swiftlint must be installed to verify custom architectural lint rules"
        )
        let configPath = Self.repoRoot.appendingPathComponent(".swiftlint.yml").path
        let fixtureRoot = try makeTempFixtureRoot()
        defer { try? FileManager.default.removeItem(at: fixtureRoot) }

        func lintSnippet(relativePath: String, code: String) throws -> (exitCode: Int32, output: String) {
            let fileURL = fixtureRoot.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try code.write(to: fileURL, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: fileURL) }
            return try runProcess(
                executable: swiftlint,
                arguments: ["lint", "--strict", "--config", configPath, relativePath],
                currentDirectory: fixtureRoot
            )
        }

        // Valid baseline passes cleanly
        let valid = try lintSnippet(
            relativePath: "Sources/PhoneAI/ValidSampleIntegration.swift",
            code: """
            import Foundation
            let mode = (task: ".transcribe", melCompute: ".cpuAndNeuralEngine", download: false)
            let lookup = Dictionary([("a", 1)], uniquingKeysWith: { _, latest in latest })
            let colorIndex = abs(-1) % 7
            """
        )
        #expect(valid.exitCode == 0, "Expected valid code to pass SwiftLint, got: \(valid.output)")

        // Every one of the 10 custom rules must reject its violating pattern
        let invalidCases: [(ruleID: String, path: String, snippet: String)] = [
            ("no_foundation_models", "Sources/PhoneAI/Bad1.swift", "import FoundationModels\n"),
            ("no_cloud_ai_endpoints", "Sources/PhoneAI/Bad2.swift", "let u = \"https://api.openai.com/v1/audio\"\n"),
            ("no_workout_keepalive", "Sources/WatchCapture/Bad3.swift", "import HealthKit\nlet s: HKWorkoutSession? = nil\n"),
            ("no_watch_ai_or_storage_imports", "Sources/WatchCapture/Bad4.swift", "import WhisperKit\n"),
            ("no_whisper_translate_task", "Sources/PhoneAI/Bad5.swift", "let opts = DecodingOptions(task: .translate)\n"),
            ("no_english_only_whisper_variant", "Sources/PhoneAI/Bad6.swift", "let v = \"openai_whisper-small.en\"\n"),
            ("no_unsafe_unique_keys_dictionary", "Sources/PhoneStorage/Bad7.swift", "let d = Dictionary(uniqueKeysWithValues: [(1, 2)])\n"),
            ("no_signed_speaker_modulo", "Apps/PhoneRecorderApp/Bad8.swift", "let c = Self.palette[speakerID % Self.palette.count]\n"),
            ("no_implicit_inference_download", "Sources/PhoneAI/BadIntegration.swift", "let cfg = Config(download: true)\n"),
            ("no_coreml_gpu_compute", "Sources/PhoneAI/Bad10.swift", "let opts = ModelComputeOptions(melCompute: .all)\n"),
        ]

        for testCase in invalidCases {
            let result = try lintSnippet(relativePath: testCase.path, code: testCase.snippet)
            #expect(
                result.exitCode != 0 && result.output.contains(testCase.ruleID),
                "Expected rule '\(testCase.ruleID)' to reject \(testCase.path), got exit=\(result.exitCode) output=\(result.output)"
            )
        }
    }

    // MARK: - Invariant script & Git hook contracts

    @Test func invariantScriptPassesOnRepo() throws {
        let script = Self.repoRoot.appendingPathComponent("Scripts/check-agent-invariants.sh").path
        let result = try runProcess(executable: "/bin/bash", arguments: [script], currentDirectory: Self.repoRoot)
        #expect(result.exitCode == 0, "Invariant script failed: \(result.output)")
    }

    @Test func commitMsgHookAcceptsConventionalAndRejectsInvalidMessages() throws {
        let hook = Self.repoRoot.appendingPathComponent(".githooks/commit-msg").path
        let tmpDir = try makeTempFixtureRoot()
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        func runHook(message: String) throws -> (exitCode: Int32, output: String) {
            let msgFile = tmpDir.appendingPathComponent("COMMIT_EDITMSG-\(UUID().uuidString)")
            try message.write(to: msgFile, atomically: true, encoding: .utf8)
            return try runProcess(executable: "/bin/bash", arguments: [hook, msgFile.path])
        }

        // Valid messages
        #expect(try runHook(message: "chore: replace unstructured prose with invariants\n").exitCode == 0)
        #expect(try runHook(message: "fix(watch): guard outbox retries\n").exitCode == 0)
        #expect(try runHook(message: "Merge branch 'main'\n").exitCode == 0)

        // Invalid messages
        #expect(try runHook(message: "wip stuff\n").exitCode != 0)
        #expect(try runHook(message: "# comment only\n").exitCode != 0)
        #expect(try runHook(message: "fix: ok subject\n\n<<<<<<< HEAD\nconflict\n").exitCode != 0)
    }

    @Test func preCommitHookBlocksPrivateAudioAndSecretEnvFiles() throws {
        let hookSource = try String(
            contentsOf: Self.repoRoot.appendingPathComponent(".githooks/pre-commit"),
            encoding: .utf8
        )
        #expect(hookSource.contains("*.m4a"))
        #expect(hookSource.contains(".env.*"))
        #expect(hookSource.contains("check-agent-invariants.sh"))
        #expect(hookSource.contains("swiftlint lint --strict"))

        // Exercise the real pre-commit hook inside a disposable temporary git repo
        let tmpRepo = try makeTempFixtureRoot()
        defer { try? FileManager.default.removeItem(at: tmpRepo) }

        _ = try runProcess(executable: "/usr/bin/git", arguments: ["init", "-q"], currentDirectory: tmpRepo)
        let badAudio = tmpRepo.appendingPathComponent("private-sample.m4a")
        try Data("audio".utf8).write(to: badAudio)
        _ = try runProcess(executable: "/usr/bin/git", arguments: ["add", "private-sample.m4a"], currentDirectory: tmpRepo)

        let hook = Self.repoRoot.appendingPathComponent(".githooks/pre-commit").path
        let audioResult = try runProcess(executable: "/bin/bash", arguments: [hook], currentDirectory: tmpRepo)
        #expect(audioResult.exitCode != 0, "pre-commit must reject staged .m4a recordings")

        _ = try runProcess(executable: "/usr/bin/git", arguments: ["reset", "-q", "private-sample.m4a"], currentDirectory: tmpRepo)
        let secretEnv = tmpRepo.appendingPathComponent(".env.local")
        try Data("SECRET=1".utf8).write(to: secretEnv)
        _ = try runProcess(executable: "/usr/bin/git", arguments: ["add", ".env.local"], currentDirectory: tmpRepo)

        let envResult = try runProcess(executable: "/bin/bash", arguments: [hook], currentDirectory: tmpRepo)
        #expect(envResult.exitCode != 0, "pre-commit must reject staged .env.local secrets")
    }
}
