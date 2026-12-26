import AudialisCore
import CoreAudio
import Foundation

/// The installed HAL plug-in: finding it, talking to it, installing it.
enum AudialisDriver {
    static let deviceUID = AUD_DEVICE_UID
    static let installedURL = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/Audialis.driver")
    static var bundledURL: URL? { Bundle.main.url(forResource: "Audialis", withExtension: "driver") }

    enum Status: Equatable {
        case missing, outdated, ready
    }

    static var status: Status {
        guard FileManager.default.fileExists(atPath: installedURL.path) else { return .missing }
        if let bundled = bundledURL.flatMap(version(of:)), bundled != version(of: installedURL) { return .outdated }
        return .ready
    }

    /// Reads the plist directly: Bundle caches it and would miss an update.
    private static func version(of driver: URL) -> String? {
        NSDictionary(contentsOf: driver.appendingPathComponent("Contents/Info.plist"))?["CFBundleVersion"] as? String
    }

    static var plugIn: AudioObject? {
        AudioObject.translate(kAudioHardwarePropertyTranslateBundleIDToPlugIn, AUD_PLUGIN_BUNDLE_ID)
    }

    static var device: AudioObject? {
        AudioObject.translate(kAudioHardwarePropertyTranslateUIDToDevice, deviceUID)
    }

    @discardableResult
    static func control(_ plugIn: AudioObject, _ request: [String: Any]) -> OSStatus {
        var address = AudioObject.address(AudioObjectPropertySelector(AUD_CONTROL_PROPERTY), AudioObject.global)
        var value = request as CFDictionary
        return withUnsafeMutablePointer(to: &value) {
            AudioObjectSetPropertyData(plugIn.id, &address, 0, nil, UInt32(MemoryLayout<CFDictionary>.size), $0)
        }
    }

    enum InstallError: LocalizedError {
        case failed(String)
        var errorDescription: String? {
            switch self { case .failed(let message): message }
        }
    }

    /// macOS asks for the administrator password. Restarting coreaudiod interrupts sound for a second.
    static func install() async throws {
        guard let source = bundledURL else { throw InstallError.failed("This copy of Audialis has no driver inside.") }
        try await runAsAdministrator(
            """
            set -e; dest=/Library/Audio/Plug-Ins/HAL/Audialis.driver; mkdir -p /Library/Audio/Plug-Ins/HAL; \
            rm -rf "$dest"; cp -R "$1" "$dest"; chown -R root:wheel "$dest"; chmod -R u+rwX,go+rX,go-w "$dest"; \
            xattr -dr com.apple.quarantine "$dest" || true; killall coreaudiod
            """,
            argument: source.path, prompt: "Audialis wants to install its audio driver.")
    }

    static func uninstall() async throws {
        try await runAsAdministrator(
            "rm -rf /Library/Audio/Plug-Ins/HAL/Audialis.driver; killall coreaudiod",
            argument: "", prompt: "Audialis wants to remove its audio driver.")
    }

    private static func runAsAdministrator(_ script: String, argument: String, prompt: String) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e", "on run argv",
            "-e", "do shell script \"/bin/sh -c \" & quoted form of item 1 of argv & \" sh \" & quoted form of item 2 of argv with prompt (item 3 of argv) with administrator privileges",
            "-e", "end run",
            script, argument, prompt,
        ]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        guard status != 0 else { return }
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        if message.contains("-128") { throw CancellationError() }   // the user pressed Cancel
        throw InstallError.failed(message.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
