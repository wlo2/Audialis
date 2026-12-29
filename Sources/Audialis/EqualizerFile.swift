import Foundation

/// Reads presets from Audialis (.yaml), Peace (.peace) and Equalizer APO or AutoEq (.txt), and writes .yaml.
/// Anything Audialis can't play the way it was meant is an error, not a silently different sound.
enum EqualizerFile {
    struct Problem: LocalizedError, Equatable {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static let extensions = ["yaml", "yml", "peace", "txt"]

    static func read(_ url: URL) throws -> Equalizer {
        guard extensions.contains(url.pathExtension.lowercased()) else {
            throw Problem("Audialis can read .peace, .txt and .yaml presets, not \u{201C}\(url.lastPathComponent)\u{201D}.")
        }
        let data = try Data(contentsOf: url)
        guard data.count < 1_000_000, let text = decode(data) else { throw Problem("This is not a preset file.") }
        return try read(text, fileName: url.lastPathComponent)
    }

    static func read(_ text: String, fileName: String) throws -> Equalizer {
        let name = (fileName as NSString).deletingPathExtension
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        switch (fileName as NSString).pathExtension.lowercased() {
        case "peace": return try readPeace(lines, name: name)
        case "yaml", "yml": return try readYAML(lines, name: name)
        default: return try readAPO(lines, name: name.replacingOccurrences(of: " ParametricEQ", with: ""))
        }
    }

    /// Windows programs write UTF-16 or an old 8-bit encoding.
    private static func decode(_ data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return String(data: data, encoding: .utf16) }
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252)
        return text?.hasPrefix("\u{FEFF}") == true ? String(text!.dropFirst()) : text
    }

    private static func make(name: String, preamp: Double?, bands: [Equalizer.Band]) throws -> Equalizer {
        guard !bands.isEmpty || (preamp ?? 0) != 0 else { throw Problem("This preset has no equalizer bands.") }
        guard bands.count <= Equalizer.bandCount else {
            throw Problem("This preset uses \(bands.count) bands. Audialis has \(Equalizer.bandCount).")
        }
        if let preamp { try check(preamp, in: Equalizer.gains, "preamp", "dB") }
        for (index, band) in bands.enumerated() {
            try check(band.frequency, in: Equalizer.frequencies, "frequency of band \(index + 1)", "Hz")
            try check(band.gain, in: Equalizer.gains, "gain of band \(index + 1)", "dB")
            try check(band.q, in: Equalizer.qualities, "Q of band \(index + 1)", "")
        }
        return Equalizer(name: name, preamp: preamp, bands: bands)
    }

    private static func check(_ value: Double, in limits: ClosedRange<Double>, _ what: String, _ unit: String) throws {
        guard !limits.contains(value) else { return }
        let range = "\(number(limits.lowerBound)) to \(number(limits.upperBound)) \(unit)".trimmingCharacters(in: .whitespaces)
        throw Problem("The \(what) is \(number(value)). Audialis can do \(range).")
    }

    private static func parse(_ text: String, _ what: String) throws -> Double {
        guard let value = Double(text.trimmingCharacters(in: .whitespaces)), value.isFinite else {
            throw Problem("The \(what) is \u{201C}\(text)\u{201D}, which is not a number.")
        }
        return value
    }

    private static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e9 ? String(Int(value)) : String(value)
    }

    // MARK: Peace

    /// Section and key names, filter numbers and defaults are those of Peace's own source code.
    private static func readPeace(_ lines: [String], name: String) throws -> Equalizer {
        var sections: [String: [String: String]] = [:]
        var section = ""
        for line in lines.map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("["), line.hasSuffix("]") {
                section = line.dropFirst().dropLast().lowercased()
            } else if let equals = line.firstIndex(of: "="), !line.hasPrefix(";") {
                sections[section, default: [:]][line[..<equals].lowercased()] = String(line[line.index(after: equals)...])
            }
        }
        func text(_ section: String, _ key: String) -> String {
            sections[section]?[key]?.trimmingCharacters(in: .whitespaces) ?? ""
        }
        func value(_ section: String, _ key: String, default fallback: Double) throws -> Double {
            let text = text(section, key)
            return text.isEmpty ? fallback : try parse(text, "value \(key) in [\(section)]")
        }

        guard sections["frequencies"] != nil || sections["general"]?["preamp"] != nil else {
            throw Problem("This is not a Peace preset.")
        }
        // Speaker 0 is all of them; its sections have no number.
        let target = text("speakers", "speakertargets0").lowercased()
        let speakers = (1...16).filter { speaker in
            let gains = sections["gains\(speaker)"]?.values.contains { Double($0) != 0 } ?? false
            let filters = sections["filters\(speaker)"]?.values.contains { Double($0) != 0 } ?? false
            return gains || filters || (Double(text("general", "preamp\(speaker)")) ?? 0) != 0
        }
        guard target.isEmpty || target == "all", speakers.isEmpty else {
            throw Problem("This preset has separate settings for single speakers. Audialis has one curve for left and right.")
        }
        guard try value("general", "graphiceq", default: 0) == 0 else {
            throw Problem("This preset is a graphic equalizer. Audialis needs a parametric one.")
        }
        guard text("general", "routing").isEmpty, sections["commands"]?.values.allSatisfy(\.isEmpty) ?? true else {
            throw Problem("This preset contains Equalizer APO commands that Audialis doesn't know.")
        }

        let sliders = Set((sections["frequencies"] ?? [:]).keys.compactMap { Int($0.dropFirst("frequency".count)) }).sorted()
        var bands: [Equalizer.Band] = []
        for slider in sliders {
            let frequency = try value("frequencies", "frequency\(slider)", default: 0)
            let gain = try value("gains", "gain\(slider)", default: 0)
            let filter = try value("filters", "filter\(slider)", default: 0)
            let isOn = try value("disabled", "disabled\(slider)", default: 0) == 0
            let shape: Equalizer.Shape? = switch filter {
            case 0: .peak
            case 14: .lowShelf
            case 15: .highShelf
            default: nil
            }
            guard let shape else {
                // Shelves (4, 5, 8, 9, 16, 17) do nothing without gain; the others always do something.
                if frequency == 0 || !isOn || (gain == 0 && [4, 5, 8, 9, 16, 17].contains(filter)) { continue }
                let names = ["PK", "LPQ", "HPQ", "BP", "LS", "HS", "NO", "AP", "LSC", "HSC", "BWLP", "BWHP", "LRLP", "LRHP",
                             "LSCQ", "HSCQ", "LSQ", "HSQ"]
                let type = Int(exactly: filter).flatMap { names.indices.contains($0) ? names[$0] : nil } ?? number(filter)
                throw Problem("Band \(slider) has the filter type \(type). Audialis has PK, LSCQ and HSCQ.")
            }
            if frequency == 0 || gain == 0 { continue }
            bands.append(.init(isOn: isOn, shape: shape, frequency: frequency, gain: gain,
                               q: try value("qualities", "quality\(slider)", default: 1.41)))
        }
        return try make(name: name, preamp: try value("general", "preamp", default: 0), bands: bands)
    }

    // MARK: Equalizer APO

    private static func readAPO(_ lines: [String], name: String) throws -> Equalizer {
        var preamp = 0.0
        var bands: [Equalizer.Band] = []
        for line in lines.map({ $0.trimmingCharacters(in: .whitespaces) }) where !line.isEmpty && !line.hasPrefix("#") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let command = line[..<colon].split(separator: " ").first?.lowercased() ?? ""
            let words = line[line.index(after: colon)...].split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
            func value(after word: String) throws -> Double? {
                guard let index = words.firstIndex(of: word), index + 1 < words.count else { return nil }
                return try parse(words[index + 1], "\(word) in \u{201C}\(line)\u{201D}")
            }
            switch command {
            case "preamp":
                preamp += try parse(words.first ?? "", "preamp")
            case "filter":
                guard words.count >= 2, words[1] != "none" else { continue }
                let shape: Equalizer.Shape? = switch words[1] {
                case "pk", "peq": .peak
                case "lsc": .lowShelf
                case "hsc": .highShelf
                default: nil
                }
                guard let shape, let frequency = try value(after: "fc"), let gain = try value(after: "gain"),
                      let q = try value(after: "q") else {
                    if words[0] == "off" { continue }
                    throw Problem("Audialis can't play this filter: \(line)")
                }
                bands.append(.init(isOn: words[0] == "on", shape: shape, frequency: frequency, gain: gain, q: q))
            case "device", "stage":
                continue
            case "channel" where words == ["all"]:
                continue
            default:
                throw Problem("Audialis can't play this line: \(line)")
            }
        }
        return try make(name: name, preamp: preamp, bands: bands)
    }

    // MARK: YAML

    static func yaml(_ equalizer: Equalizer) -> String {
        var lines = ["# Audialis equalizer"]
        if let name = equalizer.name {
            let escaped = name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            lines.append("name: \"\(escaped)\"")
        }
        lines.append("preamp: \(equalizer.preamp.map(number) ?? "auto")")
        // A band that is off and at 0 dB is just a free slot.
        let bands = equalizer.bands.filter { $0.isOn || $0.gain != 0 }
        lines.append(bands.isEmpty ? "bands: []" : "bands:")
        for band in bands {
            lines.append("  - {type: \(band.shape.rawValue), frequency: \(number(band.frequency)), "
                         + "gain: \(number(band.gain)), q: \(number(band.q))\(band.isOn ? "" : ", enabled: false")}")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The part of YAML that such a file needs, with bands on one line each or spread over several.
    private static func readYAML(_ lines: [String], name fileName: String) throws -> Equalizer {
        var name = fileName
        var preamp: Double?
        var bands: [[String: String]] = []
        var inBands = false

        func pair(_ text: Substring) throws -> (String, String) {
            guard let colon = text.firstIndex(of: ":") else { throw Problem("Can't read \u{201C}\(text)\u{201D}.") }
            let key = text[..<colon].trimmingCharacters(in: .whitespaces)
            return (key, unquote(text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
        }
        for raw in lines {
            let line = withoutComment(raw)
            var text = line.trimmingCharacters(in: .whitespaces)[...]
            if text.isEmpty || text == "---" || text == "..." { continue }
            let isItem = text.hasPrefix("-")
            if isItem || (inBands && line.first?.isWhitespace == true) {
                guard inBands else { throw Problem("Can't read \u{201C}\(text)\u{201D}.") }
                if isItem {
                    bands.append([:])
                    text = text.dropFirst().drop(while: \.isWhitespace)
                }
                if text.hasPrefix("{"), text.hasSuffix("}") { text = text.dropFirst().dropLast() }
                guard !bands.isEmpty else { throw Problem("Can't read \u{201C}\(text)\u{201D}.") }
                for part in text.split(separator: ",") {
                    let (key, value) = try pair(part)
                    bands[bands.count - 1][key] = value
                }
                continue
            }
            let (key, value) = try pair(text)
            inBands = key == "bands"
            switch key {
            case "name": name = value
            case "preamp": preamp = value == "auto" ? nil : try parse(value, "preamp")
            case "bands" where value.isEmpty || value == "[]": break
            default: throw Problem("Can't read \u{201C}\(text)\u{201D}.")
            }
        }
        return try make(name: name, preamp: preamp, bands: bands.enumerated().map { index, fields in
            let band = "band \(index + 1)"
            if let unknown = fields.keys.sorted().first(where: { !["type", "frequency", "gain", "q", "enabled"].contains($0) }) {
                throw Problem("There is an unknown setting \u{201C}\(unknown)\u{201D} in \(band).")
            }
            guard let shape = Equalizer.Shape(rawValue: fields["type"] ?? "peak") else {
                throw Problem("The type of \(band) is \u{201C}\(fields["type"] ?? "")\u{201D}. Audialis has peak, low_shelf and high_shelf.")
            }
            guard let isOn = ["true": true, "false": false][fields["enabled"] ?? "true"] else {
                throw Problem("\u{201C}enabled\u{201D} in \(band) must be true or false.")
            }
            func value(_ key: String) throws -> Double {
                guard let text = fields[key] else { throw Problem("There is no \(key) in \(band).") }
                return try parse(text, "\(key) of \(band)")
            }
            return try .init(isOn: isOn, shape: shape, frequency: value("frequency"), gain: value("gain"), q: value("q"))
        })
    }

    private static func withoutComment(_ line: String) -> String {
        var quote: Character?
        var previous: Character = " "
        for index in line.indices {
            let character = line[index]
            if let open = quote {
                if character == open, previous != "\\" { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "#", previous.isWhitespace {
                return String(line[..<index])
            }
            previous = character
        }
        return line
    }

    private static func unquote(_ text: String) -> String {
        guard text.count >= 2, let quote = text.first, quote == text.last, quote == "\"" || quote == "'" else { return text }
        let inner = String(text.dropFirst().dropLast())
        guard quote == "\"" else { return inner.replacingOccurrences(of: "''", with: "'") }
        var result = ""
        var escaped = false
        for character in inner {
            if !escaped, character == "\\" { escaped = true; continue }
            result.append(character)
            escaped = false
        }
        return result
    }
}
