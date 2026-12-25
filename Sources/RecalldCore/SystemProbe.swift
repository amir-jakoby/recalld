import Foundation

/// Bounded, read-only questions to system tools. An unavailable tool answers nil, never a guess.
public enum SystemProbe {
    public typealias Run = @Sendable (String, [String]) -> String?

    /// Blocks for at most five seconds. Call it off the main thread.
    public static func run(_ binary: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(filePath: binary)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = binary == "/usr/bin/codesign" ? pipe : FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return nil }
        guard done.wait(timeout: .now() + 5) == .success else {
            if process.isRunning { process.terminate() }
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    public static func setting(_ output: String?, on: String, off: String) -> Bool? {
        guard let output else { return nil }
        if output.contains(on) { return true }
        return output.contains(off) ? false : nil
    }

    public static func fileVault(_ run: (String, [String]) -> String? = run) -> Bool? {
        setting(run("/usr/bin/fdesetup", ["status"]), on: "FileVault is On", off: "FileVault is Off")
    }

    /// Checks whether macOS TCC records `bundleID` as granted for `service` (for example
    /// `"Accessibility"` or `"ScreenCapture"`). When true while the live API still reports missing,
    /// the stored TCC entry belongs to an older or differently signed build.
    public static func tccGranted(
        service: String, bundleID: String, _ run: (String, [String]) -> String? = run
    ) -> Bool {
        guard !service.isEmpty, !bundleID.isEmpty else { return false }
        let output = run("/usr/bin/tccutil", ["list", "-s", service, "-b", bundleID])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return output == "granted"
    }

    /// Removes a stale TCC entry for this app's own bundle ID so the user can add it fresh.
    @discardableResult
    public static func resetTCC(
        service: String, bundleID: String, _ run: (String, [String]) -> String? = run
    ) -> Bool {
        guard !service.isEmpty, !bundleID.isEmpty else { return false }
        return run("/usr/bin/tccutil", ["reset", service, bundleID]) != nil
    }

    /// `URLResourceValues.volumeIsEncrypted` is false on a FileVault startup disk, so ask diskutil.
    public static func encryptedVolume(_ url: URL, _ run: (String, [String]) -> String? = run) -> Bool? {
        guard let mount = try? url.resourceValues(forKeys: [.volumeURLKey]).volume,
            let output = run("/usr/sbin/diskutil", ["info", "-plist", mount.path]),
            // SAFETY: nil declines the optional format output pointer.
            let info = try? unsafe PropertyListSerialization.propertyList(from: Data(output.utf8), format: nil)
                as? [String: Any]
        else { return nil }
        let flags = ["FileVault", "Encryption"].compactMap { info[$0] as? Bool }
        return flags.isEmpty ? nil : flags.contains(true)
    }
}
