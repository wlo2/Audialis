import AppKit
import SwiftUI

// Plain AppKit entry point, as in TouchBro: a SwiftUI App needs a scene, and a placeholder
// Settings scene shows up as an empty window.
@main
enum AudialisApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model = AppModel()
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private var panelClosedAt: TimeInterval = 0
    private lazy var settings = SettingsWindowController(model: model)
    private lazy var equalizer = EqualizerWindowController(model: model)

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Two copies would fight over the output device.
        let copies = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
        if copies.contains(where: { $0 != .current }) {
            NSApp.terminate(nil)
            return
        }
        setUpStatusItem()
        setUpMenu()
        model.start()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        settings.show()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.shutDown()
    }

    /// The app icon's shape: one sound, quieter in steps.
    private static let menuBarIcon: NSImage = {
        let image = NSImage(size: NSSize(width: 20, height: 18), flipped: false) { _ in
            for (x, radius) in [(5.0, 4.5), (13.25, 2.75), (18.25, 1.5)] {
                NSBezierPath(ovalIn: NSRect(x: x - radius, y: 9 - radius, width: 2 * radius, height: 2 * radius)).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Audialis"
        return image
    }()

    private func setUpStatusItem() {
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem = statusItem
        if let button = statusItem.button {
            button.image = Self.menuBarIcon
            button.toolTip = "Audialis"
            button.target = self
            button.action = #selector(togglePanel)
        }

        let panel = NSHostingController(rootView: PanelView(model: model, openSettings: { [weak self] in
            self?.popover.performClose(nil)
            self?.settings.show()
        }, openEqualizer: { [weak self] device in
            self?.popover.performClose(nil)
            self?.equalizer.show(device)
        }))
        panel.sizingOptions = .preferredContentSize
        popover.contentViewController = panel
        popover.behavior = .transient
        popover.delegate = self
    }

    /// Never visible for a menu bar app, but it is what makes these keys work in its windows.
    private func setUpMenu() {
        let menu = NSMenu()
        func add(_ title: String, _ items: [(String, Selector, String)]) {
            let submenu = NSMenu(title: title)
            for (title, action, key) in items { submenu.addItem(withTitle: title, action: action, keyEquivalent: key) }
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = submenu
        }
        add("Audialis", [("Quit Audialis", #selector(NSApplication.terminate), "q")])
        add("Edit", [
            ("Undo", Selector(("undo:")), "z"), ("Redo", Selector(("redo:")), "Z"),
            ("Cut", #selector(NSText.cut), "x"), ("Copy", #selector(NSText.copy), "c"),
            ("Paste", #selector(NSText.paste), "v"), ("Select All", #selector(NSText.selectAll), "a"),
        ])
        add("Window", [("Close", #selector(NSWindow.performClose), "w")])
        NSApp.mainMenu = menu
    }

    func popoverWillClose(_ notification: Notification) {
        panelClosedAt = ProcessInfo.processInfo.systemUptime
    }

    @objc private func togglePanel() {
        guard let button = statusItem?.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else if ProcessInfo.processInfo.systemUptime - panelClosedAt > 0.08 {
            // Clicking the icon also counts as a click outside the panel, and macOS sometimes closes
            // the panel just before the click gets here. Such a click must not open it again. It
            // comes within about 25 ms; a deliberate second click takes much longer.
            NSApp.activate(ignoringOtherApps: true)
            model.panelWillOpen()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }
}

final class SettingsWindowController {
    private let model: AppModel
    private var window: NSWindow?

    init(model: AppModel) {
        self.model = model
    }

    func show() {
        let window = window ?? makeWindow()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model)))
        window.title = "Audialis Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }
}
