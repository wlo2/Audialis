import AppKit
import Darwin

/// Which app a process that plays audio belongs to. Often it isn't the app itself: Quick Look previews
/// in Finder play from QuickLookUIService, web pages in Safari from a WebKit process, and Electron
/// apps from a helper. macOS records the responsible app for each, which is also what it shows the
/// user in privacy settings.
struct AppIdentity: Equatable {
    let id: String
    let name: String
    let path: String?

    init(id: String, name: String, path: String?) {
        self.id = id
        self.name = name
        self.path = path
    }

    init?(pid: pid_t) {
        let responsible = Self.responsiblePID(pid)
        let owner = responsible > 0 ? responsible : pid

        if let app = NSRunningApplication(processIdentifier: owner), let id = app.bundleIdentifier {
            self.init(id: id, name: app.localizedName ?? id, path: app.bundleURL?.path)
            return
        }
        guard let executable = Self.executablePath(owner) else { return nil }
        if let bundlePath = Self.outermostBundle(of: executable), let bundle = Bundle(path: bundlePath),
           let id = bundle.bundleIdentifier {
            self.init(id: id, name: FileManager.default.displayName(atPath: bundlePath), path: bundlePath)
            return
        }
        let file = (executable as NSString).lastPathComponent
        self.init(id: executable, name: Self.friendlyNames[file] ?? file, path: executable)
    }

    private static let friendlyNames = ["systemsoundserverd": "System Sounds"]

    static func outermostBundle(of path: String) -> String? {
        var current = ""
        for component in (path as NSString).pathComponents {
            current = (current as NSString).appendingPathComponent(component)
            if component.hasSuffix(".app") || component.hasSuffix(".appex") { return current }
        }
        return nil
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
    }

    /// Private but stable since macOS 10.14; without it, helpers would be listed as themselves.
    private static let responsiblePID: (pid_t) -> pid_t = {
        typealias Function = @convention(c) (pid_t) -> pid_t
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return { _ in -1 } }
        return unsafeBitCast(symbol, to: Function.self)
    }()
}
