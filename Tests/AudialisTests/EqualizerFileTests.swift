import Foundation
import Testing
@testable import Audialis

struct EqualizerFileTests {
    private func problem(_ text: String, _ file: String) -> String? {
        do {
            _ = try EqualizerFile.read(text, fileName: file)
            return nil
        } catch {
            return (error as? EqualizerFile.Problem)?.errorDescription ?? "other error"
        }
    }

    private let peace = """
    [Speakers]
    SpeakerId0=0
    SpeakerTargets0=all
    SpeakerId1=1
    SpeakerTargets1=L
    [General]
    PreAmp=-5
    [Frequencies]
    Frequency1=20
    Frequency2=290
    Frequency3=1630
    Frequency4=4970
    [Gains]
    Gain1=5
    Gain2=-2
    Gain4=-4.5
    [Qualities]
    Quality1=1
    Quality4=6
    [Filters]
    Filter1=14
    Filter4=15
    [Disabled]
    Disabled4=1
    [Frequencies1]
    Frequency1=10
    [Qualities1]
    Quality1=1.41
    """

    @Test func readsPeace() throws {
        let equalizer = try EqualizerFile.read(peace.replacingOccurrences(of: "\n", with: "\r\n"), fileName: "My DAC.peace")
        #expect(equalizer.name == "My DAC" && equalizer.preamp == -5 && equalizer.isOn)
        #expect(Array(equalizer.bands.prefix(3)) == [
            .init(shape: .lowShelf, frequency: 20, gain: 5, q: 1),
            .init(frequency: 290, gain: -2, q: 1.41),       // Peace's own default
            .init(isOn: false, shape: .highShelf, frequency: 4970, gain: -4.5, q: 6),
        ])                                                  // band 3 has no gain, so it does nothing
        #expect(equalizer.bands.count == 10 && equalizer.bands.dropFirst(3).allSatisfy { !$0.isOn && $0.gain == 0 })
    }

    @Test func refusesPeacePresetsItCannotPlay() {
        #expect(problem(peace + "\n[Gains1]\nGain1=3", "a.peace")?.contains("single speakers") == true)
        #expect(problem(peace.replacingOccurrences(of: "Filter1=14", with: "Filter1=2"), "a.peace")?.contains("HPQ") == true)
        #expect(problem(peace.replacingOccurrences(of: "Filter1=14", with: "Filter1=1e99"), "a.peace") != nil)
        #expect(problem(peace.replacingOccurrences(of: "Gain1=5", with: "Gain1=loud"), "a.peace")?.contains("not a number") == true)
        #expect(problem("[General]\nPreAmp=0\nGraphicEQ=1", "a.peace")?.contains("graphic") == true)
        #expect(problem("hello", "a.peace") == "This is not a Peace preset.")
        let many = (1...13).map { "Frequency\($0)=\($0 * 100)" }.joined(separator: "\n")
        let gains = (1...13).map { "Gain\($0)=1" }.joined(separator: "\n")
        #expect(problem("[Frequencies]\n\(many)\n[Gains]\n\(gains)", "a.peace")?.contains("13 bands") == true)
    }

    @Test func readsAutoEq() throws {
        let text = """
        Preamp: -5.7 dB
        Filter 1: ON LSC Fc 105 Hz Gain 6.7 dB Q 0.70
        Filter 2: ON PK Fc 1810 Hz Gain 3.8 dB Q 1.75
        Filter 3: OFF HSC Fc 10000 Hz Gain 0.1 dB Q 0.70
        """
        let equalizer = try EqualizerFile.read(text, fileName: "Some Headphone ParametricEQ.txt")
        #expect(equalizer.name == "Some Headphone" && equalizer.preamp == -5.7)
        #expect(Array(equalizer.bands.prefix(3)) == [
            .init(shape: .lowShelf, frequency: 105, gain: 6.7, q: 0.7), .init(frequency: 1810, gain: 3.8, q: 1.75),
            .init(isOn: false, shape: .highShelf, frequency: 10000, gain: 0.1, q: 0.7),
        ])
        #expect(problem("Filter 1: ON HP Fc 30 Hz", "a.txt")?.contains("HP") == true)
        #expect(problem("GraphicEQ: 20 1; 30 2", "a.txt") != nil)
        #expect(problem("Channel: L\nFilter 1: ON PK Fc 30 Hz Gain 1 dB Q 1", "a.txt") != nil)
        #expect(problem("shopping list", "a.txt") == "This preset has no equalizer bands.")
    }

    @Test func yamlKeepsEverything() throws {
        var equalizer = Equalizer(name: "Quote \" # and \\ slash: yes", preamp: -5.25, bands: [
            .init(shape: .lowShelf, frequency: 20.5, gain: 5, q: 0.707),
            .init(isOn: false, shape: .highShelf, frequency: 8000, gain: -4.2, q: 7),
            .init(frequency: 1630, gain: 0.1 + 0.2, q: 3),
        ])
        #expect(try EqualizerFile.read(EqualizerFile.yaml(equalizer), fileName: "x.yaml") == equalizer)
        equalizer.preamp = nil
        #expect(try EqualizerFile.read(EqualizerFile.yaml(equalizer), fileName: "x.yaml") == equalizer)
        #expect(try EqualizerFile.read(EqualizerFile.yaml(Equalizer()), fileName: "x.yaml").bands == Equalizer().bands)
    }

    @Test func readsYamlWrittenByHand() throws {
        let text = """
        ---
        name: Night   # quieter
        preamp: auto
        bands:
          - type: low_shelf
            frequency: 100
            gain: -6
            q: 0.7

          - {frequency: 3000, gain: 2, q: 1, enabled: false}
        """
        let equalizer = try EqualizerFile.read(text, fileName: "x.yml")
        #expect(equalizer.name == "Night" && equalizer.preamp == nil)
        #expect(Array(equalizer.bands.prefix(2)) == [.init(shape: .lowShelf, frequency: 100, gain: -6, q: 0.7),
                                                     .init(isOn: false, frequency: 3000, gain: 2, q: 1)])
        #expect(problem("bands:\n  - {frequency: 100, gian: 3, q: 1}", "x.yaml")?.contains("gian") == true)
        #expect(problem("bands:\n  - {frequency: 100, q: 1}", "x.yaml") == "There is no gain in band 1.")
        #expect(problem("bands:\n  - {frequency: 100, gain: 99, q: 1}", "x.yaml")?.contains("-30 to 30 dB") == true)
        #expect(problem("just text", "x.yaml") != nil)
    }

    @Test func readsWindowsEncodings() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Café \(UUID()).peace")
        defer { try? FileManager.default.removeItem(at: url) }
        for encoding in [String.Encoding.utf16, .windowsCP1252, .utf8] {
            try (peace + "\n[General]\nDescription=é").write(to: url, atomically: true, encoding: encoding)
            #expect(try EqualizerFile.read(url).activeBands.count == 2)
        }
        try Data([0xFF, 0xD8, 0x00, 0x01]).write(to: url)
        #expect(throws: (any Error).self) { try EqualizerFile.read(url) }
        // Anything can be dropped on the window.
        #expect(throws: EqualizerFile.Problem.self) { try EqualizerFile.read(url.deletingPathExtension().appendingPathExtension("jpg")) }
        #expect(throws: EqualizerFile.Problem.self) { try EqualizerFile.read(FileManager.default.temporaryDirectory) }
    }

    @Test func renamedPresetSurvivesExport() throws {
        var equalizer = Equalizer(name: "Arya Amir", preamp: -5, bands: [.init(frequency: 20, gain: 5)])
        equalizer.rename("  Арья: \"night\"\r\n# 2\u{2028}\t#3 ")
        #expect(equalizer.name == "Арья: \"night\" # 2 #3")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).yaml")
        defer { try? FileManager.default.removeItem(at: url) }
        try EqualizerFile.yaml(equalizer).write(to: url, atomically: true, encoding: .utf8)
        #expect(try EqualizerFile.read(url) == equalizer)
        equalizer.rename(" \n ")
        #expect(equalizer.name == nil)
    }
}
