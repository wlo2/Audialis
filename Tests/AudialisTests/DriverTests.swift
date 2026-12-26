import AudialisCore
import DriverHarness
import Foundation
import Testing

/// The driver has global state, so these run in order.
@Suite(.serialized) struct DriverTests {
    /// The app's end of the connection.
    final class App {
        let shared: OpaquePointer
        let path: String
        private var lock: Int32 = -1

        init() throws {
            var buffer = [CChar](repeating: 0, count: 64)
            var fd: Int32 = -1
            shared = try #require(aud_shared_create(&buffer, buffer.count, &fd))
            path = String(cString: buffer)
            lock = fd
        }

        func attach(rate: Double = 48000, latency: Int = 1000) -> OSStatus {
            harness_control(["path": path, "rate": rate, "latency": latency] as CFDictionary)
        }

        func quit() {
            close(lock)
            unlink(path)
            usleep(100_000)     // the driver's watcher runs on its own thread
        }

        func client(_ pid: Int32) -> (slot: UInt32, info: AudClientInfo)? {
            for slot in 0..<UInt32(AUD_MAX_CLIENTS) {
                var info = AudClientInfo()
                if aud_client_get(shared, slot, &info), info.pid == pid { return (slot, info) }
            }
            return nil
        }
    }

    init() { #expect(harness_load()) }

    @Test func deviceExistsOnlyWhileTheAppRuns() throws {
        #expect(harness_device_count() == 0)
        let app = try App()
        #expect(app.attach(rate: 44100, latency: 1234) == noErr)
        #expect(harness_device_count() == 1)
        #expect(harness_sample_rate() == 44100)
        #expect(harness_latency() == 1234)
        #expect(harness_check_properties() > 0)
        app.quit()
        #expect(harness_device_count() == 0)
    }

    @Test func sampleRateFollowsTheRealDevice() throws {
        let app = try App()
        #expect(app.attach() == noErr)
        #expect(harness_control(["rate": 96000.0] as CFDictionary) == noErr)
        usleep(50_000)
        #expect(harness_sample_rate() == 96000)
        #expect(harness_control(["rate": -1.0] as CFDictionary) != noErr)
        app.quit()
    }

    @Test func nameFollowsTheRealDevice() throws {
        let app = try App()
        #expect(harness_control(["name": "Speakers (Audialis)"] as CFDictionary) == noErr)
        #expect(app.attach() == noErr)
        for _ in 0..<1000 { #expect(harness_copy_name() as String == "Speakers (Audialis)") }     // ownership is right
        #expect(harness_control(["name": "Kopfhörer 🎧 (Audialis)"] as CFDictionary) == noErr)
        usleep(50_000)
        #expect(harness_copy_name() as String == "Kopfhörer 🎧 (Audialis)")
        #expect(harness_control(["name": ""] as CFDictionary) != noErr)
        #expect(harness_control(["name": 5] as CFDictionary) != noErr)
        app.quit()
    }

    @Test func foreignFilesAreRefused() throws {
        let path = "/private/tmp/audialis-test-\(getpid())"
        FileManager.default.createFile(atPath: path, contents: Data(count: 4096))
        defer { unlink(path) }
        #expect(harness_control(["path": path] as CFDictionary) != noErr)
        #expect(harness_control(["path": "/etc/hosts"] as CFDictionary) != noErr)
        #expect(harness_control(["path": "/nowhere"] as CFDictionary) != noErr)
        #expect(harness_device_count() == 0)
    }

    @Test func eachClientHasItsOwnVolume() throws {
        let app = try App()
        #expect(app.attach() == noErr)
        harness_add_client(11, 111, "com.apple.quicklook.QuickLookUIService" as CFString)
        harness_add_client(12, 222, nil)
        let quiet = try #require(app.client(111))
        #expect(quiet.info.heard == 0)

        aud_client_set_gain(app.shared, quiet.slot, 0.25)
        #expect(abs(harness_process(11, 0.8, 512) - 0.2) < 0.001)
        #expect(abs(harness_process(11, 0.8, 512) - 0.2) < 0.001)
        #expect(harness_process(12, 0.8, 512) == 0.8)
        #expect(try #require(app.client(111)).info.heard == 2)

        #expect(harness_process(12, 0, 512) == 0)       // silence is not "played a sound"
        #expect(try #require(app.client(222)).info.heard == 1)
        harness_remove_client(11)
        harness_remove_client(12)
        app.quit()
    }

    @Test func knownHelpersStartQuietBeforeTheAppReacts() throws {
        let app = try App()
        aud_hints_begin(app.shared)
        aud_hints_add(app.shared, "com.apple.quicklook.QuickLookUIService", 0.1)
        aud_hints_end(app.shared)
        #expect(app.attach() == noErr)
        harness_add_client(21, 333, "com.apple.quicklook.QuickLookUIService" as CFString)
        // The very first sample must already be quiet: no fade from full volume.
        #expect(abs(harness_process(21, 1, 1) - 0.1) < 0.001)
        harness_remove_client(21)
        app.quit()
    }

    @Test func startWaitsForTheOutputButNotForever() throws {
        let app = try App()
        #expect(app.attach() == noErr)
        harness_add_client(31, 444, nil)
        #expect(!aud_output_wanted(app.shared))
        let waited = harness_start(31)
        #expect(waited > 0.3 && waited < 0.7)
        #expect(aud_output_wanted(app.shared) && harness_io_running(app.shared))
        harness_stop(31)
        #expect(!aud_output_wanted(app.shared) && !harness_io_running(app.shared))

        _ = harness_start(31)
        harness_remove_client(31)                       // crashed while playing
        #expect(!harness_io_running(app.shared))
        app.quit()
    }

    @Test func mixLandsAtItsSampleTimeAcrossTheRingEnd() throws {
        let app = try App()
        #expect(app.attach() == noErr)
        harness_write_mix(65536 - 100, 0.5, 512)
        #expect(harness_ring_sample(app.shared, 65535) == 0.5)
        #expect(harness_ring_sample(app.shared, 411) == 0.5)
        #expect(harness_ring_sample(app.shared, 412) == 0)
        app.quit()
    }

    /// Real devices run up to a few hundred ppm off. Without correction, 200 ppm is a dropout every few minutes.
    @Test(arguments: [(48000.0, 0.0), (48000, 0.0003), (44100, -0.0003), (96000, 0.0001)])
    func playbackIsGaplessWhenClocksDrift(rate: Double, drift: Double) {
        let result = harness_simulate(rate, drift, 0, 120, 512, 512)
        #expect(result.badFrames == 0)
        #expect(result.resyncs == 0)
        #expect(result.worstErrorAfterSettling < 4)
    }

    @Test func playbackPullsItselfBackIntoPlace() {
        let result = harness_simulate(48000, 0.0002, 300, 60, 512, 512)
        #expect(result.resyncs == 0)
        #expect(abs(result.finalError) < 4)
    }
}
