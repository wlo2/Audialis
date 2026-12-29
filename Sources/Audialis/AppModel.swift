import Foundation
import Observation

/// What the UI shows. The engine owns the truth and sends snapshots.
@Observable
final class AppModel {
    private(set) var snapshot = AudioEngine.Snapshot()
    private(set) var isInstalling = false
    var installError: String?
    var showsAllApps = false
    /// Apps listed first. Taken when the panel opens, so rows don't jump away while a slider moves.
    private var appsOnTop: Set<String> = []
    @ObservationIgnored private var changes = 0

    @ObservationIgnored private let engine = AudioEngine()

    var devices: [LadderDevice] { snapshot.settings.ladder.devices }
    var apps: [AppVolume] { snapshot.settings.volumes.listed(first: appsOnTop) }

    func start() {
        engine.onChange = { [weak self] in self?.receive($0) }
        engine.start()
    }

    func shutDown() {
        engine.shutDown()
    }

    /// A snapshot from before the latest change would make a control that is being dragged jump back.
    private func receive(_ new: AudioEngine.Snapshot) {
        var new = new
        if new.change < changes { new.settings = snapshot.settings }
        snapshot = new
    }

    // MARK: Apps

    func panelWillOpen() {
        showsAllApps = false
        appsOnTop = snapshot.settings.volumes.adjusted
    }

    /// Shown at once, so the slider doesn't wait for the engine.
    func setVolume(_ volume: Double, of app: AppVolume) {
        changeApp(app.id) {
            $0.volume = volume
            $0.muted = false
        }
    }

    func toggleMute(of app: AppVolume) {
        changeApp(app.id) { $0.muted.toggle() }
    }

    func remove(_ app: AppVolume) {
        change { $0.volumes.remove(app.id) }
    }

    func setPerAppVolume(_ enabled: Bool) {
        change { $0.perAppVolume = enabled }
    }

    private func changeApp(_ id: String, _ edit: @escaping (inout AppVolume) -> Void) {
        change { $0.volumes.update(id, edit) }
    }

    // MARK: Devices

    func isConnected(_ device: LadderDevice) -> Bool { snapshot.connected.contains(device.uid) }

    /// The active device was chosen by hand and isn't the one the order would give.
    var isOverridden: Bool {
        guard snapshot.settings.switchesAutomatically, let active = snapshot.active else { return false }
        return active != devices.first(where: isConnected)?.uid
    }

    func use(_ device: LadderDevice) {
        engine.use(device.uid)
    }

    func followPriority() {
        change { $0.ladder.clearPick() }
    }

    func moveDevices(from source: IndexSet, to destination: Int) {
        change { $0.ladder.move(from: source, to: destination) }
    }

    func forget(_ device: LadderDevice) {
        change { $0.ladder.forget(device.uid) }
    }

    func setSwitchesAutomatically(_ enabled: Bool) {
        snapshot.settings.switchesAutomatically = enabled
        engine.setSwitchesAutomatically(enabled)
    }

    private func change(_ edit: @escaping (inout AudioEngine.Settings) -> Void) {
        edit(&snapshot.settings)
        changes += 1
        engine.change(number: changes, edit)
    }

    // MARK: Equalizer

    func equalizer(for device: LadderDevice) -> Equalizer {
        snapshot.settings.equalizers[Equalizer.key(forDevice: device.uid)] ?? Equalizer()
    }

    func changeEqualizer(for device: LadderDevice, _ edit: @escaping (inout Equalizer) -> Void) {
        let key = Equalizer.key(forDevice: device.uid)
        change { edit(&$0.equalizers[key, default: Equalizer()]) }
    }

    // MARK: Driver

    func installDriver() { runInstaller(AudialisDriver.install) }
    func uninstallDriver() { runInstaller(AudialisDriver.uninstall) }

    private func runInstaller(_ action: @escaping () async throws -> Void) {
        guard !isInstalling else { return }
        isInstalling = true
        installError = nil
        Task { @MainActor in
            do {
                try await action()
                try await Task.sleep(for: .seconds(1.5))    // coreaudiod is restarting
            } catch is CancellationError {
            } catch {
                installError = error.localizedDescription
            }
            isInstalling = false
            engine.driverChanged()
        }
    }
}
