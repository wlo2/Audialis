import AudialisCore
import DriverHarness
import Foundation
import Testing
@testable import Audialis

struct EqualizerTests {
    /// Plays sound through the renderer. `equalizer` is asked before every buffer; nil leaves it as it is.
    private func play(_ input: [Float], rate: Double, _ equalizer: @escaping (Int) -> Equalizer?) -> [Float] {
        var output = [Float](repeating: 0, count: input.count)
        harness_play(rate, input, &output, UInt32(input.count / 2)) { renderer, frame in
            guard let equalizer = equalizer(Int(frame)) else { return }
            let bands = equalizer.activeBands.map(\.core)
            aud_renderer_set_equalizer(renderer!, equalizer.effectivePreamp, bands, UInt32(bands.count))
        }
        return output
    }

    private func sine(_ frequency: Double, rate: Double, level: Double, frames: Int) -> [Float] {
        (0..<frames).flatMap { frame in
            let value = Float(level * sin(2 * .pi * frequency * Double(frame) / rate))
            return [value, -value]
        }
    }

    /// Level of one frequency in dB, measured over whole periods at the end of the left or right channel.
    private func measure(_ sound: [Float], _ frequency: Double, rate: Double, channel: Int) -> Double {
        let periods = (0.5 * frequency).rounded(.down)
        let count = Int((periods * rate / frequency).rounded())
        let first = sound.count / 2 - count
        var real = 0.0, imaginary = 0.0
        for i in 0..<count {
            let angle = 2 * Double.pi * frequency * Double(first + i) / rate
            real += Double(sound[(first + i) * 2 + channel]) * cos(angle)
            imaginary += Double(sound[(first + i) * 2 + channel]) * sin(angle)
        }
        return 20 * log10(hypot(real, imaginary) * 2 / Double(count))
    }

    /// The formulas of Robert Bristow-Johnson's Audio EQ Cookbook, written out independently of the app.
    private func cookbook(_ band: Equalizer.Band, at frequency: Double, rate: Double) -> Double {
        let a = pow(10, band.gain / 40), w0 = 2 * .pi * band.frequency / rate
        let alpha = sin(w0) / (2 * band.q), c = cos(w0), root = 2 * a.squareRoot() * alpha
        let b: [Double], d: [Double]
        switch band.shape {
        case .peak:
            b = [1 + alpha * a, -2 * c, 1 - alpha * a]
            d = [1 + alpha / a, -2 * c, 1 - alpha / a]
        case .lowShelf:
            b = [a * ((a + 1) - (a - 1) * c + root), 2 * a * ((a - 1) - (a + 1) * c), a * ((a + 1) - (a - 1) * c - root)]
            d = [(a + 1) + (a - 1) * c + root, -2 * ((a - 1) + (a + 1) * c), (a + 1) + (a - 1) * c - root]
        case .highShelf:
            b = [a * ((a + 1) + (a - 1) * c + root), -2 * a * ((a - 1) + (a + 1) * c), a * ((a + 1) + (a - 1) * c - root)]
            d = [(a + 1) - (a - 1) * c + root, 2 * ((a - 1) - (a + 1) * c), (a + 1) - (a - 1) * c - root]
        }
        func magnitude(_ k: [Double]) -> Double {
            let w = 2 * Double.pi * frequency / rate
            return hypot(k[0] + k[1] * cos(w) + k[2] * cos(2 * w), k[1] * sin(w) + k[2] * sin(2 * w))
        }
        return 20 * log10(magnitude(b) / magnitude(d))
    }

    private static let mixed = Equalizer(name: nil, preamp: -6, bands: [
        .init(shape: .lowShelf, frequency: 105, gain: 6.7, q: 0.7),
        .init(frequency: 63, gain: -3, q: 0.5),
        .init(frequency: 1810, gain: 3.8, q: 1.75),
        .init(frequency: 4970, gain: -4, q: 6),
        .init(shape: .highShelf, frequency: 9000, gain: -5, q: 0.7),
    ])

    @Test(arguments: [44100.0, 48000, 96000, 384000])
    func playsExactlyTheCurve(rate: Double) {
        for frequency in [25.0, 63, 110, 1000, 1810, 4970, 9000, 15000] {
            let output = play(sine(frequency, rate: rate, level: 0.25, frames: Int(rate)), rate: rate) { $0 == 0 ? Self.mixed : nil }
            let expected = 20 * log10(0.25) - 6 + Self.mixed.activeBands.reduce(0) { $0 + cookbook($1, at: frequency, rate: rate) }
            for channel in [0, 1] {
                #expect(abs(measure(output, frequency, rate: rate, channel: channel) - expected) < 0.01, "\(frequency) Hz")
            }
        }
    }

    @Test func drawsExactlyWhatItPlays() {
        for frequency in stride(from: 20.0, to: 20000, by: 37) {
            let expected = Self.mixed.activeBands.reduce(0) { $0 + cookbook($1, at: frequency, rate: Equalizer.displayRate) }
            #expect(abs(Self.mixed.level(at: frequency) - expected) < 1e-9)
        }
    }

    @Test func leavesSoundUntouchedWithoutEqualizer() {
        let noise = (0..<20000).map { _ in Float.random(in: -1...1) }
        #expect(play(noise, rate: 48000) { _ in Equalizer() } == noise)
        // Also after one was used and switched off again.
        let output = play(noise, rate: 48000) { $0 == 0 ? Self.mixed : $0 == 2048 ? Equalizer() : nil }
        #expect(output[..<4096] != noise[..<4096])
        #expect(output.suffix(12000) == noise.suffix(12000))
    }

    /// A click is a sudden jump: energy far above the tone, where a clean tone has none.
    @Test func draggingDoesNotClick() {
        let rate = 48000.0
        let tone = sine(200, rate: rate, level: 0.5, frames: 48000)
        func roughness(_ sound: [Float]) -> Float {
            let left = stride(from: 0, to: sound.count, by: 2).map { sound[$0] }
            // The fourth difference all but removes a 200 Hz tone.
            return (4..<left.count).map { i in
                abs(left[i] - 4 * left[i - 1] + 6 * left[i - 2] - 4 * left[i - 3] + left[i - 4])
            }.max()!
        }
        let dragged = play(tone, rate: rate) { frame in
            let step = Double(frame / 512)
            var equalizer = Equalizer(name: nil, preamp: -12, bands: [.init(frequency: 200, gain: 0)])
            equalizer.updateBand(0) {
                $0.gain = 12 * sin(step / 7)
                $0.frequency = 200 * pow(2, sin(step / 5))
            }
            return equalizer
        }
        let switched = play(tone, rate: rate) { $0 == 0 ? Equalizer() : ($0 / 512) % 8 == 0 ? (($0 / 4096) % 2 == 0 ? Equalizer() : Self.mixed) : nil }
        // The same kind of change without a fade, to see that the measure works.
        var hard = tone
        for i in 48120..<hard.count { hard[i] *= 0.5 }
        #expect(roughness(hard) > 0.5)
        #expect(roughness(dragged) < 1e-4)
        // A straight fade has slight corners where it begins and ends.
        #expect(roughness(switched) < roughness(hard) / 300)
    }

    @Test func recoversFromInvalidSamples() {
        var input = sine(1000, rate: 48000, level: 0.25, frames: 48000)
        input[3000] = .nan
        input[5001] = .infinity
        let output = play(input, rate: 48000) { $0 == 0 ? Self.mixed : nil }
        #expect(!output.contains { !$0.isFinite })
        #expect(abs(measure(output, 1000, rate: 48000, channel: 0) - (20 * log10(0.25) - 6 + Self.mixed.level(at: 1000))) < 0.01)
    }

    @Test func automaticPreampLeavesNoRoomForClipping() {
        var equalizer = Equalizer()
        #expect(equalizer.effectivePreamp == 0 && !equalizer.isAudible)
        equalizer.updateBand(5) { $0.gain = -8 }
        #expect(equalizer.effectivePreamp == 0 && equalizer.isAudible)
        equalizer.updateBand(2) { $0.gain = 6; $0.q = 12 }
        equalizer.updateBand(3) { $0.gain = 4 }
        #expect(equalizer.overshoot <= 0.0001 && equalizer.overshoot > -0.11)
        equalizer.preamp = -2
        #expect(equalizer.overshoot > 4)
        equalizer.isOn = false
        #expect(!equalizer.isAudible)
    }

    @Test func bandsStayWithinLimits() {
        var equalizer = Equalizer()
        equalizer.updateBand(0) { $0.frequency = 1e6; $0.gain = -99; $0.q = 0 }
        #expect(equalizer.bands[0] == .init(frequency: 22000, gain: -30, q: 0.1))
        equalizer.updateBand(99) { $0.gain = 1 }
        #expect(equalizer.bands.count == 10)
    }

    @Test func followsTheDeviceToAnotherPort() {
        let key = Equalizer.key(forDevice: "AppleUSBAudioEngine:Maker:Some DAC:100000:2")
        #expect(key == Equalizer.key(forDevice: "AppleUSBAudioEngine:Maker:Some DAC:3140000:2"))
        #expect(key != Equalizer.key(forDevice: "AppleUSBAudioEngine:Maker:Other DAC:100000:2"))
        #expect(Equalizer.key(forDevice: "BuiltInSpeakerDevice") == "BuiltInSpeakerDevice")
        #expect(Equalizer.key(forDevice: "AppleUSBAudioEngine:odd") == "AppleUSBAudioEngine:odd")
    }

    @Test func settingsOfOlderVersionsSurvive() throws {
        let old = """
        {"softwareVolumes":{"dac":0.5},"perAppVolume":false,"switchesAutomatically":true,"softwareMutes":["tv"],
         "ladder":{"devices":[{"uid":"dac","name":"DAC","kind":1}],"pick":"dac"},
         "volumes":{"apps":[{"id":"finder","name":"Finder","volume":0.3,"muted":false}],"helpers":{}}}
        """
        var settings = try JSONDecoder().decode(AudioEngine.Settings.self, from: Data(old.utf8))
        #expect(settings.ladder.devices.map(\.uid) == ["dac"] && settings.ladder.pick == "dac")
        #expect(settings.volumes.apps.first?.volume == 0.3)
        #expect(settings.softwareVolumes == ["dac": 0.5] && settings.softwareMutes == ["tv"] && !settings.perAppVolume)
        #expect(settings.equalizers.isEmpty)
        settings.equalizers["dac"] = Self.mixed
        #expect(try JSONDecoder().decode(AudioEngine.Settings.self, from: JSONEncoder().encode(settings)) == settings)
    }

    @Test func graphFindsPointsUnderTheMouse() {
        let plot = EqualizerPlot(size: CGSize(width: 700, height: 300), range: 12)
        #expect(abs(plot.x(20) - 12) < 1e-9 && abs(plot.x(20000) - 688) < 1e-9)
        #expect(plot.y(12) == 12 && plot.y(-12) == 288)
        for band in Self.mixed.activeBands {
            let point = plot.point(of: band)
            #expect(abs(plot.frequency(atX: point.x) / band.frequency - 1) < 0.006 && abs(plot.level(atY: point.y) - band.gain) < 0.051)
        }
        let point = plot.point(of: Self.mixed.bands[2])
        #expect(plot.band(at: CGPoint(x: point.x + 5, y: point.y - 5), in: Self.mixed, preferring: nil) == 2)
        #expect(plot.band(at: CGPoint(x: point.x, y: point.y + 60), in: Self.mixed, preferring: 2) == nil)
        #expect(plot.level(atY: -500) == 12 && plot.frequency(atX: 9999) == 20000)
        #expect(EqualizerPlot.range(for: Equalizer(name: nil, preamp: nil, bands: [.init(frequency: 1000, gain: 13)])) == 18)
    }

    @Test(arguments: [("0,7", 0.7), ("0.7", 0.7), ("-6.5", -6.5), ("-6,5", -6.5), ("\u{2212}4", -4), (" 4970 ", 4970),
                      ("+3", 3), ("-4 dB", -4), ("", nil), ("abc", nil), ("NaN", nil), ("-", nil)] as [(String, Double?)])
    func typedNumbers(_ text: String, _ number: Double?) {
        #expect(Equalizer.number(text) == number)
    }
}
