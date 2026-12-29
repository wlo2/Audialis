import AudialisCore
import Foundation

/// A parametric equalizer for one model of output device. Pure settings; the renderer does the sound.
struct Equalizer: Codable, Equatable {
    enum Shape: String, Codable, CaseIterable {
        case peak, lowShelf = "low_shelf", highShelf = "high_shelf"
    }

    struct Band: Codable, Equatable {
        var isOn = true
        var shape = Shape.peak
        var frequency: Double       // Hz
        var gain = 0.0              // dB
        var q = 1.0

        /// How much this band changes `frequency`, in dB.
        func level(at frequency: Double) -> Double {
            guard isOn else { return 0 }
            var band = core
            return aud_eq_band_response(&band, Equalizer.displayRate, frequency)
        }

        var core: AudEqBand {
            let shape = switch shape {
            case .peak: AUD_EQ_PEAK
            case .lowShelf: AUD_EQ_LOW_SHELF
            case .highShelf: AUD_EQ_HIGH_SHELF
            }
            return AudEqBand(shape: shape, frequency: frequency, gain: gain, q: q)
        }
    }

    static let bandCount = Int(AUD_EQ_BANDS)
    static let frequencies = 10.0...22000.0
    static let gains = -30.0...30.0
    static let qualities = 0.1...50.0
    /// The curve depends on the sample rate only close to its upper limit.
    static let displayRate = 48000.0

    var isOn = true
    /// Taken from the imported preset, or typed; nil until there is one.
    private(set) var name: String?
    /// In dB; nil lowers the sound just enough that no boost can clip.
    var preamp: Double?
    /// Always `bandCount` of them. The ones that are off are free to use.
    private(set) var bands: [Band]

    /// Flat, with one band per octave.
    init() {
        bands = Self.octaves.map { Band(frequency: $0) }
    }

    init(name: String?, preamp: Double?, bands: [Band]) {
        self.name = name
        self.preamp = preamp
        self.bands = bands.prefix(Self.bandCount)
            + Self.octaves.dropFirst(bands.count).map { Band(isOn: false, frequency: $0) }
    }

    private static let octaves = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000.0]

    /// An empty name removes it. Always one line, since presets are exported line by line.
    mutating func rename(_ text: String) {
        let words = text.components(separatedBy: .whitespacesAndNewlines.union(.controlCharacters)).filter { !$0.isEmpty }
        name = words.isEmpty ? nil : words.joined(separator: " ")
    }

    mutating func updateBand(_ index: Int, _ change: (inout Band) -> Void) {
        guard bands.indices.contains(index) else { return }
        change(&bands[index])
        bands[index].frequency = bands[index].frequency.clamped(to: Self.frequencies)
        bands[index].gain = bands[index].gain.clamped(to: Self.gains)
        bands[index].q = bands[index].q.clamped(to: Self.qualities)
    }

    /// Bands that do something.
    var activeBands: [Band] { bands.filter { $0.isOn && $0.gain != 0 } }

    /// False when sound passes through unchanged.
    var isAudible: Bool { isOn && (!activeBands.isEmpty || (preamp ?? 0) != 0) }

    /// What all bands together do at `frequency`, in dB, without the preamp.
    func level(at frequency: Double) -> Double {
        bands.reduce(0) { $0 + $1.level(at: frequency) }
    }

    /// The highest point of the curve; 0 when nothing is boosted.
    var peak: Double {
        let steps = 480
        let ratio = Self.frequencies.upperBound / Self.frequencies.lowerBound
        let grid = (0...steps).map { Self.frequencies.lowerBound * pow(ratio, Double($0) / Double(steps)) }
        return (grid + activeBands.map(\.frequency)).map(level).max().map { max($0, 0) } ?? 0
    }

    /// In steps of 0.1 dB, rounded to the safe side.
    var automaticPreamp: Double {
        let tenths = (peak * 10 - 0.001).rounded(.up)
        return tenths > 0 ? -tenths / 10 : 0
    }

    var effectivePreamp: Double { preamp ?? automaticPreamp }

    /// How far a full-scale tone at the loudest frequency would go over the limit, in dB.
    var overshoot: Double { peak + effectivePreamp }

    /// Reads what was typed or pasted, such as "0,7", "0.7" or "-4 dB". Presets are mostly written with
    /// a dot, also where numbers are normally written with a comma.
    static func number(_ text: String) -> Double? {
        let format = FloatingPointFormatStyle<Double>.number.locale(Locale(identifier: "en_US_POSIX"))
        let value = try? format.parseStrategy.parse(text.replacingOccurrences(of: ",", with: "."))
        return value?.isFinite == true ? value : nil
    }

    /// Which devices share an equalizer. macOS names USB devices after maker, product, port and
    /// interface; without the last two, the setting follows the DAC to another port.
    static func key(forDevice uid: String) -> String {
        let parts = uid.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.first == "AppleUSBAudioEngine", parts.count >= 5 else { return uid }
        return parts.dropLast(2).joined(separator: ":")
    }
}

extension Comparable {
    func clamped(to limits: ClosedRange<Self>) -> Self {
        min(max(self, limits.lowerBound), limits.upperBound)
    }
}
