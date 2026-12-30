import ServiceManagement
import SwiftUI

struct SettingsView: View {
    let model: AppModel
    @State private var launchAtLoginEnabled = LaunchAtLogin.isEnabled
    @State private var launchAtLoginRefused = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Output Priority").font(.headline)
                Toggle("Switch to the highest connected device automatically", isOn: Binding(
                    get: { model.snapshot.settings.switchesAutomatically },
                    set: { model.setSwitchesAutomatically($0) }
                ))
                Text("A device you choose by hand, here or in the Sound menu, stays until it is disconnected or a higher one connects.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Audio Driver").font(.headline)
                    Spacer()
                    Text(driverStatus)
                        .foregroundStyle(model.snapshot.driver == .ready ? .green : .secondary)
                }
                if model.snapshot.driver == .ready {
                    Toggle("Per-app volume", isOn: Binding(
                        get: { model.snapshot.settings.perAppVolume },
                        set: { model.setPerAppVolume($0) }
                    ))
                    Text("While this is on, the Sound menu shows your device with \"(Audialis)\" added. Sound is not recorded and never leaves this Mac.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Uninstall Driver…") { model.uninstallDriver() }.disabled(model.isInstalling)
                        if model.isInstalling { ProgressView().controlSize(.small) }
                    }
                    if let error = model.installError {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                } else {
                    DriverSetupView(model: model)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Toggle("Start With macOS", isOn: Binding(
                    get: { launchAtLoginEnabled },
                    set: {
                        launchAtLoginEnabled = LaunchAtLogin.setEnabled($0)
                        launchAtLoginRefused = launchAtLoginEnabled != $0
                    }
                ))
                if launchAtLoginRefused {
                    Text("macOS refused the change. If Audialis is already in Login Items, remove it there and try again.")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                }
            }

            Divider()

            VStack(spacing: 2) {
                Text("v" + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"))
                Text("gggggJJJJJJJJJJJJJEEEEEEEBBBBbbbBDDDDDDDDdddddddDDDDT Industries 2026")
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(20)
        .frame(width: 440, alignment: .topLeading)
        .onAppear {
            launchAtLoginEnabled = LaunchAtLogin.isEnabled
            launchAtLoginRefused = false
        }
    }

    private var driverStatus: String {
        switch model.snapshot.driver {
        case .missing: "Not installed"
        case .outdated: "Update needed"
        case .ready: "Installed"
        }
    }
}

enum LaunchAtLogin {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// Returns the real state afterwards, so a failed change flips the toggle back.
    static func setEnabled(_ enabled: Bool) -> Bool {
        _ = try? (enabled ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister())
        return isEnabled
    }
}
