import AudioToolbox
import CoreAudio
import Foundation
import os

/// Decides which device plays, and routes sound through the driver so apps can have their own volume.
/// Everything runs on one serial queue, because Core Audio calls can take a while; the UI gets snapshots.
final class AudioEngine {
    struct Settings: Codable, Equatable {
        var ladder = PriorityLadder()
        var volumes = AppVolumes()
        var switchesAutomatically = true
        var perAppVolume = true
        /// Volume and mute for devices that have none of their own, by `LadderDevice.withoutPort`.
        var softwareVolumes: [String: Float] = [:]
        var softwareMutes: Set<String> = []
        /// By `Equalizer.key`.
        var equalizers: [String: Equalizer] = [:]
        /// Missing in settings of versions that kept a USB device once for every port.
        var ignoresPorts = true
    }

    struct Snapshot: Equatable {
        var settings = Settings()
        var connected: Set<String> = []
        var active: String?
        var driver = AudialisDriver.Status.missing
        var isRouting = false
        var problem: String?
        /// The newest numbered change these settings include.
        var change = 0
    }

    var onChange: ((Snapshot) -> Void)?

    private static let settingsKey = "settings"
    private let log = Logger(subsystem: "com.example.Audialis", category: "engine")
    private let queue = DispatchQueue(label: "audialis.engine", qos: .userInitiated)

    private var state = Snapshot()
    private var devices: [OutputDevice] = []
    private var hasSeenDevices = false
    private var systemListeners: [AudioListener] = []

    private var bridge: PlaybackBridge?
    private var route: PlaybackBridge.Route?
    private var virtualDevice: AudioObject?
    private var target: OutputDevice?
    private var alertsFollow = false
    /// The name the Sound menu last had a chance to read, and the detour that made it look.
    private var nameInMenu: String?
    private var lastDetour: (uid: String, date: Date)?
    private var targetListeners: [AudioListener] = []
    private var virtualListeners: [AudioListener] = []

    private struct Seen { var generation: UInt32; var app: AppIdentity?; var heard: UInt32 }
    private var seen: [UInt32: Seen] = [:]
    private var hearingTimer: DispatchSourceTimer?
    private var lingering: DispatchWorkItem?
    private var pendingReconcile: DispatchWorkItem?

    /// macOS picks an output by itself when devices come and go; that isn't the user choosing.
    private var lastTopologyChange = Date.distantPast
    private let topologySettleTime: TimeInterval = 4
    private var lastVolumeWrite = Date.distantPast
    private var takeovers: [Date] = []
    private var pausedByConflict = false
    private var routingFailures = 0

    // MARK: Commands from the UI

    func start() {
        queue.async { [self] in
            if let data = UserDefaults.standard.data(forKey: Self.settingsKey),
               let saved = try? JSONDecoder().decode(Settings.self, from: data) {
                state.settings = saved
            }
            lastTopologyChange = Date()     // whatever is the output now is macOS's choice, not a fresh pick
            listenToSystem()
            reconcile()
        }
    }

    /// Gives sound back to the real device. Blocks until done; for quitting.
    func shutDown() {
        queue.sync {
            save()
            stopRouting()
        }
    }

    func change(number: Int? = nil, _ edit: @escaping (inout Settings) -> Void) {
        queue.async { [self] in
            if let number { state.change = number }
            let before = state.settings
            edit(&state.settings)
            guard state.settings != before else {
                publish()
                return
            }
            save()
            if state.settings.volumes != before.volumes { applyGains() }
            if state.settings.equalizers != before.equalizers { applyEqualizer() }
            if state.settings.ladder != before.ladder || state.settings.perAppVolume != before.perAppVolume
                || state.settings.switchesAutomatically != before.switchesAutomatically {
                resetProblems()
                reconcile()
            } else {
                publish()
            }
        }
    }

    func use(_ uid: String) {
        queue.async { [self] in
            state.settings.ladder.choose(uid)
            save()
            resetProblems()
            reconcile()
        }
    }

    func setSwitchesAutomatically(_ automatic: Bool) {
        queue.async { [self] in
            let active = state.active
            change { settings in
                settings.switchesAutomatically = automatic
                if automatic {
                    settings.ladder.clearPick()
                } else if let active {
                    settings.ladder.choose(active)      // stay where we are
                }
            }
        }
    }

    /// After the driver was installed, updated or removed.
    func driverChanged() {
        queue.async { [self] in
            resetProblems()
            reconcile()
        }
    }

    private func resetProblems() {
        pausedByConflict = false
        takeovers = []
        routingFailures = 0
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(state.settings) else { return }
        UserDefaults.standard.set(data, forKey: Self.settingsKey)
    }

    private func publish() {
        let snapshot = state
        DispatchQueue.main.async { [self] in onChange?(snapshot) }
    }

    // MARK: System events

    private func listenToSystem() {
        let system = AudioObject.system
        systemListeners = [
            system.listen(kAudioHardwarePropertyDevices, on: queue) { [weak self] in self?.reconcileSoon() },
            system.listen(kAudioHardwarePropertyDefaultOutputDevice, on: queue) { [weak self] in self?.defaultChanged() },
            system.listen(kAudioHardwarePropertyServiceRestarted, on: queue) { [weak self] in self?.serviceRestarted() },
        ]
    }

    private func serviceRestarted() {
        log.notice("coreaudiod restarted")
        lastTopologyChange = Date()
        closeBridge()
        reconcileSoon(after: 1)
    }

    /// A device often announces itself several times while it connects.
    private func reconcileSoon(after delay: TimeInterval = 0.15) {
        if refreshDevices() { publish() }
        pendingReconcile?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reconcile() }
        pendingReconcile = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// The user can also choose in the Sound menu. That counts as a pick, and Audialis takes over again.
    private func defaultChanged() {
        refreshDevices()
        guard let current = OutputDevice.systemDefault, current != expectedDefault else { return }
        let isDetour = lastDetour.map { $0.uid == current && Date().timeIntervalSince($0.date) < 0.5 } ?? false
        if !isDetour, current != AudialisDriver.deviceUID, current != target?.uid,
           Date().timeIntervalSince(lastTopologyChange) > topologySettleTime,
           devices.contains(where: { $0.uid == current }) {
            log.notice("picked in the system: \(current, privacy: .public)")
            state.settings.ladder.choose(current)
            save()
        }
        reconcileSoon()
    }

    private var expectedDefault: String? {
        state.isRouting ? AudialisDriver.deviceUID : target?.uid
    }

    // MARK: Deciding

    /// Returns true when devices came or went.
    @discardableResult
    private func refreshDevices() -> Bool {
        let old = Set(devices.map(\.uid))
        devices = OutputDevice.connected()
        let connected = Set(devices.map(\.uid))
        // After a relaunch nothing has arrived; it was all there before.
        let arrived = hasSeenDevices ? connected.subtracting(old) : []
        hasSeenDevices = true
        state.settings.ladder.update(connected: devices.map(\.ladder), arrived: arrived,
                                     automatic: state.settings.switchesAutomatically)
        state.connected = connected
        guard connected != old else { return false }
        lastTopologyChange = Date()
        resetProblems()
        save()
        return true
    }

    /// Compares what should be with what is, and fixes the difference. Safe to call at any time.
    private func reconcile() {
        refreshDevices()
        defer { publish() }
        state.driver = AudialisDriver.status
        state.problem = nil

        let ladder = state.settings.ladder
        guard let uid = ladder.choice(connected: state.connected, automatic: state.settings.switchesAutomatically),
              let device = devices.first(where: { $0.uid == uid }) else {
            closeBridge()
            target = nil
            state.active = nil
            return
        }
        if device != target { log.notice("output: \(device.ladder.name, privacy: .public)") }
        moveAlerts(from: target?.uid ?? OutputDevice.systemDefault, to: device)
        target = device
        state.active = uid

        if state.settings.perAppVolume, state.driver == .ready, routingFailures < 3 {
            startRouting()
        } else {
            stopRouting()
            if routingFailures >= 3 {
                state.problem = "Per-app volume is off: sound could not be played on \(device.ladder.name) through Audialis."
            }
        }
        takeOver()
    }

    /// Alert sounds have their own output in macOS and would stay on the speakers. They move along,
    /// unless the user sends them somewhere else.
    private func moveAlerts(from old: String?, to device: OutputDevice) {
        let current = OutputDevice.alertDevice
        // When a device disconnects, macOS has already moved them by itself.
        let oldIsGone = old.map { !state.connected.contains($0) } ?? false
        if current != device.uid, current == old || current == AudialisDriver.deviceUID || (oldIsGone && alertsFollow) {
            OutputDevice.makeAlertDevice(device.object)
        }
        alertsFollow = OutputDevice.alertDevice == device.uid
    }

    /// Makes the right device the system output, unless another app keeps undoing it.
    private func takeOver() {
        guard !pausedByConflict else {
            state.problem = "Another app keeps changing the sound output, so Audialis stopped. Quit the other app, then pick a device here."
            return
        }
        guard let object = state.isRouting ? virtualDevice : target?.object,
              let wanted = expectedDefault, OutputDevice.systemDefault != wanted else { return }
        takeovers = takeovers.filter { Date().timeIntervalSince($0) < 10 } + [Date()]
        if takeovers.count > 6 {
            log.error("another app keeps changing the output; giving up")
            pausedByConflict = true
            takeOver()
            return
        }
        OutputDevice.makeSystemDefault(object)
    }

    // MARK: Routing through the driver

    private func startRouting() {
        guard let target, let newRoute = PlaybackBridge.Route(target.object) else {
            stopRouting()
            return
        }
        if bridge == nil && !openBridge(newRoute) {
            closeBridge()
            state.problem = "The audio driver is installed but does not respond. Restarting the Mac usually helps."
            return
        }
        guard newRoute != route else { return }

        // A new device, or the same one with another sample rate.
        let deviceChanged = newRoute.device != route?.device
        route = newRoute
        bridge?.stop()
        if deviceChanged {
            listenToTarget()
            adoptVolumeOfTarget()
            applyEqualizer()
        }
        if let plugIn = AudialisDriver.plugIn { AudialisDriver.control(plugIn, newRoute.driverSettings) }
        updatePlayback()
    }

    private func openBridge(_ newRoute: PlaybackBridge.Route) -> Bool {
        guard let plugIn = AudialisDriver.plugIn else { return false }
        seen = [:]
        route = nil
        bridge = PlaybackBridge(plugIn: plugIn, route: newRoute, startingGains: state.settings.volumes.startingGains,
                                queue: queue) { [weak self] in self?.driverEvent() }
        guard bridge != nil else { return false }

        // The device shows up a moment after the driver accepts the connection.
        for _ in 0..<100 {
            if let device = AudialisDriver.device {
                virtualDevice = device
                virtualListeners = [kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute].map {
                    device.listen($0, AudioObject.output, on: queue) { [weak self] in self?.masterVolumeChanged() }
                } + [device.listen(kAudioObjectPropertyName, on: queue) { [weak self] in self?.refreshSoundMenu() }]
                nameInMenu = newRoute.name
                lastTopologyChange = Date()
                state.isRouting = true
                log.notice("routing through the driver")
                return true
            }
            usleep(20_000)
        }
        log.error("the driver did not publish its device")
        return false
    }

    /// macOS's Sound menu doesn't notice that a device was renamed, only that the output changed. So the
    /// output takes a detour over a real device. Apps may follow for some milliseconds, without their
    /// volume; a device with a volume of its own keeps that from being loud. Without one, wait for silence.
    private func refreshSoundMenu() {
        guard let route, let target, let virtualDevice, let bridge, nameInMenu != route.name,
              virtualDevice.string(kAudioObjectPropertyName) == route.name,
              OutputDevice.systemDefault == AudialisDriver.deviceUID else { return }
        let quiet = ([target] + devices).first { hasHardwareVolume($0.object) }
        guard let detour = quiet ?? (bridge.wantsOutput ? nil : target) else { return }
        nameInMenu = route.name
        lastDetour = (detour.uid, Date())
        OutputDevice.makeSystemDefault(detour.object)
        OutputDevice.makeSystemDefault(virtualDevice)
        log.info("refreshed the Sound menu: \(route.name, privacy: .public)")
    }

    /// Hands the output back to the real device first, so nothing plays into a device about to vanish.
    private func stopRouting() {
        guard state.isRouting else { return }
        if let target, OutputDevice.systemDefault == AudialisDriver.deviceUID {
            OutputDevice.makeSystemDefault(target.object)
        }
        closeBridge()
    }

    private func closeBridge() {
        if bridge != nil { lastTopologyChange = Date() }
        lingering?.cancel()
        lingering = nil
        hearingTimer?.cancel()
        hearingTimer = nil
        virtualListeners = []
        targetListeners = []
        virtualDevice = nil
        route = nil
        bridge?.close()
        bridge = nil
        state.isRouting = false
    }

    private func driverEvent() {
        scanClients()
        updatePlayback()
    }

    /// The real device runs only while some app plays, plus a few seconds so the next sound starts at once.
    private func updatePlayback() {
        guard let bridge, let route else { return }
        if bridge.wantsOutput {
            lingering?.cancel()
            lingering = nil
            if !bridge.isPlaying {
                let status = bridge.play(route)
                if status != noErr {
                    routingFailures += 1
                    log.error("could not start the output: \(status)")
                    reconcileSoon(after: 0.5)
                    self.route = nil        // makes reconcile set it up again
                }
            }
            startHearing()
        } else if bridge.isPlaying, lingering == nil {
            refreshSoundMenu()
            let work = DispatchWorkItem { [weak self] in
                self?.lingering = nil
                self?.bridge?.stop()
                self?.hearingTimer?.cancel()
                self?.hearingTimer = nil
                self?.updatePlayback()      // in case something started just now
            }
            lingering = work
            queue.asyncAfter(deadline: .now() + 5, execute: work)
        }
    }

    // MARK: Apps

    private func startHearing() {
        guard hearingTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.3, repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in self?.scanClients() }
        hearingTimer = timer
        timer.resume()
    }

    /// Gives every client the volume of its app, and lists apps once they make a sound.
    private func scanClients() {
        guard let bridge else { return }
        var changed = false
        var learned = false
        for client in bridge.clients where client.pid != getpid() {
            var entry = seen[client.slot] ?? Seen(generation: 0, app: nil, heard: 0)
            if entry.generation != client.generation {
                entry = Seen(generation: client.generation, app: AppIdentity(pid: client.pid), heard: 0)
                if let app = entry.app {
                    bridge.setGain(state.settings.volumes.gain(for: app.id), slot: client.slot)
                }
            }
            if client.heard != entry.heard {
                entry.heard = client.heard
                if let app = entry.app {
                    if state.settings.volumes.played(app) {
                        log.notice("heard \(app.name, privacy: .public)")
                        changed = true
                    }
                    if state.settings.volumes.learn(helper: client.bundleID, playsFor: app.id) { learned = true }
                }
            }
            seen[client.slot] = entry
        }
        if learned { bridge.setStartingGains(state.settings.volumes.startingGains) }
        if changed || learned { save() }
        if changed { publish() }
    }

    private func applyEqualizer() {
        guard let target else { return }
        bridge?.setEqualizer(state.settings.equalizers[Equalizer.key(forDevice: target.uid)])
    }

    private func applyGains() {
        guard let bridge else { return }
        for (slot, entry) in seen {
            if let app = entry.app { bridge.setGain(state.settings.volumes.gain(for: app.id), slot: slot) }
        }
        bridge.setStartingGains(state.settings.volumes.startingGains)
    }

    // MARK: Master volume

    // The volume keys act on the Audialis device; its volume is passed on to the real one. Devices
    // without a volume (HDMI, many DACs) get it applied in software.

    private static let hardwareVolume = AudioObjectPropertySelector(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)

    private func hasHardwareVolume(_ device: AudioObject) -> Bool {
        device.isSettable(Self.hardwareVolume, AudioObject.output)
    }

    private func hasHardwareMute(_ device: AudioObject) -> Bool {
        device.isSettable(kAudioDevicePropertyMute, AudioObject.output)
    }

    private func listenToTarget() {
        guard let target else { return }
        let output = AudioObject.output
        targetListeners = [
            target.object.listen(kAudioDevicePropertyNominalSampleRate, on: queue) { [weak self] in self?.reconcileSoon() },
            target.object.listen(Self.hardwareVolume, output, on: queue) { [weak self] in self?.targetVolumeChanged() },
            target.object.listen(kAudioDevicePropertyMute, output, on: queue) { [weak self] in self?.targetVolumeChanged() },
        ]
    }

    private func adoptVolumeOfTarget() {
        guard let target, let virtualDevice else { return }
        let output = AudioObject.output
        let volume = hasHardwareVolume(target.object)
            ? target.object.get(Self.hardwareVolume, output, empty: Float(0)) ?? 1
            : state.settings.softwareVolumes[target.volumeKey] ?? 1
        let muted = hasHardwareMute(target.object)
            ? target.object.uint32(kAudioDevicePropertyMute, output) == 1
            : state.settings.softwareMutes.contains(target.volumeKey)
        lastVolumeWrite = Date()
        virtualDevice.set(kAudioDevicePropertyVolumeScalar, output, to: volume)
        virtualDevice.set(kAudioDevicePropertyMute, output, to: UInt32(muted ? 1 : 0))
        applySoftwareVolume(volume, muted)
    }

    private func applySoftwareVolume(_ volume: Float, _ muted: Bool) {
        guard let target else { return }
        let level = hasHardwareVolume(target.object) ? 1 : AppVolume.gain(forSlider: Double(volume))
        bridge?.setSoftwareGain(muted && !hasHardwareMute(target.object) ? 0 : level)
    }

    private func masterVolumeChanged() {
        guard let target, let virtualDevice, route != nil else { return }
        let output = AudioObject.output
        guard let volume = virtualDevice.get(kAudioDevicePropertyVolumeScalar, output, empty: Float(0)),
              let mute = virtualDevice.uint32(kAudioDevicePropertyMute, output) else { return }
        let muted = mute == 1

        if hasHardwareVolume(target.object) {
            let current = target.object.get(Self.hardwareVolume, output, empty: Float(0)) ?? -1
            if abs(current - volume) > 0.005 {
                lastVolumeWrite = Date()
                target.object.set(Self.hardwareVolume, output, to: volume)
            }
        } else if state.settings.softwareVolumes[target.volumeKey] != volume {
            state.settings.softwareVolumes[target.volumeKey] = volume
            save()
        }
        if hasHardwareMute(target.object) {
            if target.object.uint32(kAudioDevicePropertyMute, output) != mute {
                lastVolumeWrite = Date()
                target.object.set(kAudioDevicePropertyMute, output, to: mute)
            }
        } else if state.settings.softwareMutes.contains(target.volumeKey) != muted {
            if muted { state.settings.softwareMutes.insert(target.volumeKey) } else { state.settings.softwareMutes.remove(target.volumeKey) }
            save()
        }
        applySoftwareVolume(volume, muted)
    }

    /// The device's own buttons, such as the AirPods stem. Echoes of our own writes, rounded by the
    /// hardware, are ignored so the two volumes don't chase each other.
    private func targetVolumeChanged() {
        guard Date().timeIntervalSince(lastVolumeWrite) > 0.3, let target, let virtualDevice else { return }
        let output = AudioObject.output
        if hasHardwareVolume(target.object), let volume = target.object.get(Self.hardwareVolume, output, empty: Float(0)),
           abs((virtualDevice.get(kAudioDevicePropertyVolumeScalar, output, empty: Float(0)) ?? 0) - volume) > 0.01 {
            virtualDevice.set(kAudioDevicePropertyVolumeScalar, output, to: volume)
        }
        if hasHardwareMute(target.object), let mute = target.object.uint32(kAudioDevicePropertyMute, output),
           virtualDevice.uint32(kAudioDevicePropertyMute, output) != mute {
            virtualDevice.set(kAudioDevicePropertyMute, output, to: mute)
        }
    }
}

extension AudioEngine.Settings {
    /// Settings saved by an older version lack what was added since; everything else must survive.
    init(from decoder: Decoder) throws {
        self.init()
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, into value: inout T) throws {
            value = try saved.decodeIfPresent(T.self, forKey: key) ?? value
        }
        try read(.ladder, into: &ladder)
        try read(.volumes, into: &volumes)
        try read(.switchesAutomatically, into: &switchesAutomatically)
        try read(.perAppVolume, into: &perAppVolume)
        try read(.softwareVolumes, into: &softwareVolumes)
        try read(.softwareMutes, into: &softwareMutes)
        try read(.equalizers, into: &equalizers)
        if !saved.contains(.ignoresPorts) {
            ladder.mergePorts()
            // Of two volumes for one device, the quieter can't surprise anyone.
            softwareVolumes = Dictionary(softwareVolumes.map { (LadderDevice.withoutPort($0), $1) }, uniquingKeysWith: min)
            softwareMutes = Set(softwareMutes.map(LadderDevice.withoutPort))
        }
    }
}
