import Darwin
import Foundation
import Testing

@testable import RecalldMedia

struct OrtRuntimeTests {
    @Test func rejectIncompatibleTensorBeforeReadingOutput() throws {
        try OrtFloatOutput(shape: [1, 2], values: [0, 1]).validate([1, 2])
        #expect(throws: OrtError.self) { try OrtFloatOutput(shape: [1], values: [0, 1]).validate([1, 2]) }
        #expect(throws: OrtError.self) { try OrtFloatOutput(shape: [1, 2], values: [0]).validate([1, 2]) }
        #expect(throws: OrtError.self) { try OrtFloatOutput(shape: [0], values: []).validate([0]) }
        #expect(throws: OrtError.self) { try OrtFloatOutput(shape: [Int.max, 2], values: [0]).validate([Int.max, 2]) }
    }

    @Test func telemetryIsDisabledBeforeEnvironmentCreation() async throws {
        // A fresh process avoids a previously initialized OrtEnv, CF home cache, or a
        // concurrent test changing the environment. CI detection would mask a regression.
        await #expect(processExitsWith: .success) {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            for key in ["HOME", "CFFIXED_USER_HOME", "RECALLD_HOME"] {
                guard setenv(key, directory.path, 1) == 0 else { exit(2) }
            }
            for key in ["CI", "GITHUB_ACTIONS", "TF_BUILD", "GITLAB_CI", "CIRCLECI", "BUILDKITE", "JENKINS_URL"] {
                unsetenv(key)
            }
            setenv("ORT_DISABLE_TELEMETRY", "0", 1)
            let version = try OrtRuntime().versionString
            guard version == "1.32.0",
                String(cString: getenv("ORT_DISABLE_TELEMETRY")) == "1"
            else { exit(3) }
            let store = directory.appending(path: "Library/Application Support/Microsoft/DeveloperTools/.onnxruntime")
            if FileManager.default.fileExists(atPath: store.path) { exit(4) }
        }
    }
}
