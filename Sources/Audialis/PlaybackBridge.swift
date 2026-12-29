import AudialisCore
import CoreAudio
import Foundation

/// One connection to the driver: the shared memory, the thread that waits for the driver's events,
/// and the renderer that plays the mix on a real device. While it is open, the Audialis device exists.
final class PlaybackBridge {
    /// Owns the mapping, so it can't go away under the event thread.
    private final class Memory {
        let pointer: OpaquePointer
        init(_ pointer: OpaquePointer) { self.pointer = pointer }
        deinit { aud_shared_destroy(pointer) }
    }

    /// How a real device is played: settings that must match on both sides.
    struct Route: Equatable {
        let device: AudioObject
        let name: String            // the Sound menu shows this for the Audialis device
        let sampleRate: Double
        let delay: Double           // frames from the driver's clock to the device's output
        let latency: Int            // frames until the sound is heard; apps use it to keep video in sync
        let left: UInt32
        let right: UInt32

        init?(_ device: AudioObject) {
            guard let rate = device.get(kAudioDevicePropertyNominalSampleRate, empty: Double(0)), rate > 0 else { return nil }
            let output = AudioObject.output
            let buffer = device.uint32(kAudioDevicePropertyBufferFrameSize) ?? 512
            let safety = device.uint32(kAudioDevicePropertySafetyOffset, output) ?? 0
            let deviceLatency = device.uint32(kAudioDevicePropertyLatency, output) ?? 0
            let streamLatency = device.list(kAudioDevicePropertyStreams, output, empty: AudioObjectID(0)).first
                .flatMap { AudioObject(id: $0).uint32(kAudioStreamPropertyLatency) } ?? 0
            let stereo = device.list(kAudioDevicePropertyPreferredChannelsForStereo, output, empty: UInt32(0))

            self.device = device
            // Like "MacBook Air Speakers (Audialis)", so it stays clear what is playing.
            name = "\(device.string(kAudioObjectPropertyName)?.prefix(200) ?? "Output") (Audialis)"
            sampleRate = rate
            // The device takes a buffer one buffer (plus its safety offset) early, and the whole of it
            // must have been written by then. 256 frames cover scheduling jitter.
            delay = Double(2 * buffer + safety + 256)
            latency = Int(delay) + Int(deviceLatency + streamLatency)
            left = stereo.count == 2 ? stereo[0] : 1
            right = stereo.count == 2 ? stereo[1] : 2
        }

        var driverSettings: [String: Any] { ["rate": sampleRate, "latency": latency, "name": name] }
    }

    struct Client {
        let slot: UInt32
        let generation: UInt32
        let pid: pid_t
        let heard: UInt32
        let bundleID: String
    }

    private let memory: Memory
    private var lock: Int32
    private let renderer: OpaquePointer
    private(set) var isPlaying = false

    /// `onEvent` runs on `queue` whenever a client comes or goes, or sound starts or stops.
    init?(plugIn: AudioObject, route: Route, startingGains: [String: Float], queue: DispatchQueue,
          onEvent: @escaping () -> Void) {
        var path = [CChar](repeating: 0, count: 64)
        lock = -1
        guard let shared = aud_shared_create(&path, path.count, &lock) else { return nil }
        memory = Memory(shared)
        renderer = aud_renderer_create(shared)
        setStartingGains(startingGains)

        var request = route.driverSettings
        request["path"] = String(cString: path)
        let status = AudialisDriver.control(plugIn, request)
        // The driver has it open by now; without a name, nothing else can open it.
        unlink(path)
        guard status == noErr else {
            close()
            return nil
        }

        let memory = memory
        let thread = Thread { [weak self] in
            while true {
                let seen = aud_event_sequence(memory.pointer)
                guard self != nil else { return }
                queue.async { if self?.lock != -1 { onEvent() } }
                aud_event_wait(memory.pointer, seen)
            }
        }
        thread.name = "audialis.events"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    deinit {
        close()
        aud_renderer_destroy(renderer)
        aud_event_post(memory.pointer)      // lets the thread notice
    }

    /// Letting go of the lock makes the driver remove its device.
    func close() {
        aud_renderer_stop(renderer)
        isPlaying = false
        guard lock >= 0 else { return }
        Darwin.close(lock)
        lock = -1
    }

    var wantsOutput: Bool { aud_output_wanted(memory.pointer) }

    func play(_ route: Route) -> OSStatus {
        let status = aud_renderer_start(renderer, route.device.id, route.sampleRate, route.delay, route.left, route.right)
        isPlaying = status == noErr
        return status
    }

    func stop() {
        aud_renderer_stop(renderer)
        isPlaying = false
    }

    func setSoftwareGain(_ gain: Float) {
        aud_renderer_set_gain(renderer, gain)
    }

    /// nil plays the sound as it is.
    func setEqualizer(_ equalizer: Equalizer?) {
        let equalizer = equalizer.flatMap { $0.isAudible ? $0 : nil }
        let bands = equalizer?.activeBands.map(\.core) ?? []
        aud_renderer_set_equalizer(renderer, equalizer?.effectivePreamp ?? 0, bands, UInt32(bands.count))
    }

    func setGain(_ gain: Float, slot: UInt32) {
        aud_client_set_gain(memory.pointer, slot, gain)
    }

    func setStartingGains(_ gains: [String: Float]) {
        aud_hints_begin(memory.pointer)
        for (bundleID, gain) in gains { aud_hints_add(memory.pointer, bundleID, gain) }
        aud_hints_end(memory.pointer)
    }

    var clients: [Client] {
        (0..<UInt32(AUD_MAX_CLIENTS)).compactMap { slot in
            var info = AudClientInfo()
            guard aud_client_get(memory.pointer, slot, &info) else { return nil }
            let bundleID = withUnsafeBytes(of: info.bundleID) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            return Client(slot: slot, generation: info.generation, pid: info.pid, heard: info.heard, bundleID: bundleID)
        }
    }
}
