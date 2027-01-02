import Foundation

enum DeviceKind: Int, Codable {
    case headphones, external, builtIn, other

    var symbol: String {
        switch self {
        case .headphones: "headphones"
        case .external: "hifispeaker"
        case .builtIn: "laptopcomputer"
        case .other: "display"
        }
    }
}

struct LadderDevice: Codable, Identifiable, Equatable {
    let uid: String
    var name: String
    var kind: DeviceKind

    var id: String { uid }

    /// macOS names a USB device without a serial number after the port it is in, such as
    /// "AppleUSBAudioEngine:Maker:Product:1100000:2". Without the port, it is the same device everywhere.
    static func withoutPort(_ uid: String) -> String {
        var parts = uid.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.first == "AppleUSBAudioEngine", parts.count >= 5 else { return uid }
        let port = parts.count - 2
        guard (1...8).contains(parts[port].count), parts[port].allSatisfy(\.isHexDigit) else { return uid }
        parts[port] = ""
        return parts.joined(separator: ":")
    }
}

/// The user's order of output devices, and which one should play. Pure logic, no Core Audio.
struct PriorityLadder: Codable, Equatable {
    /// Highest priority first. Devices stay listed while disconnected.
    private(set) var devices: [LadderDevice] = []
    /// A device the user chose by hand, which wins over the order until something better arrives.
    private(set) var pick: String?

    /// Records what is connected now. `arrived` are the devices that were not there a moment ago.
    mutating func update(connected: [LadderDevice], arrived: Set<String>, automatic: Bool) {
        for device in connected {
            if let index = rank(of: device.uid) ?? rankOnAnotherPort(device, connected: connected) {
                if pick == devices[index].uid { pick = device.uid }
                devices[index] = device
            } else {
                insert(device)
            }
        }
        guard automatic, let pick else { return }
        let gone = !connected.contains { $0.uid == pick }
        let pickRank = rank(of: pick) ?? .max
        let outranked = arrived.contains { (rank(of: $0) ?? .max) < pickRank }
        if gone || outranked { self.pick = nil }
    }

    func choice(connected: Set<String>, automatic: Bool) -> String? {
        if let pick, connected.contains(pick) { return pick }
        return devices.first { connected.contains($0.uid) }?.uid
    }

    mutating func choose(_ uid: String) {
        pick = uid
    }

    mutating func clearPick() {
        pick = nil
    }

    /// Changing the order is also a wish to have it followed.
    mutating func move(from source: IndexSet, to destination: Int) {
        let moving = source.map { devices[$0] }
        let before = source.filter { $0 < destination }.count
        for index in source.sorted(by: >) { devices.remove(at: index) }
        devices.insert(contentsOf: moving, at: destination - before)
        pick = nil
    }

    /// Where a row dragged by `distance` rows lands.
    static func destination(from index: Int, distance: Double, count: Int) -> Int {
        let last = Double(max(count - 1, 0))
        return Int(min(max(Double(index) + distance.rounded(), 0), last))
    }

    mutating func forget(_ uid: String) {
        devices.removeAll { $0.uid == uid }
        if pick == uid { pick = nil }
    }

    func rank(of uid: String) -> Int? {
        devices.firstIndex { $0.uid == uid }
    }

    /// The place of a device that was plugged into another port. Two of the same kind can be connected
    /// at once, so a device that is still there keeps its own place.
    private func rankOnAnotherPort(_ device: LadderDevice, connected: [LadderDevice]) -> Int? {
        let wanted = LadderDevice.withoutPort(device.uid)
        return devices.firstIndex { listed in
            LadderDevice.withoutPort(listed.uid) == wanted && !connected.contains { $0.uid == listed.uid }
        }
    }

    /// Versions up to 1.0.1 listed a USB device once for every port. Keeps the highest place.
    mutating func mergePorts() {
        var places: [String: String] = [:]
        for device in devices {
            let key = LadderDevice.withoutPort(device.uid)
            if places[key] == nil { places[key] = device.uid }
        }
        devices.removeAll { places[LadderDevice.withoutPort($0.uid)] != $0.uid }
        pick = pick.map { places[LadderDevice.withoutPort($0)] ?? $0 }
    }

    /// New devices start in a sensible place: headphones, then external sound cards, then the Mac's
    /// speakers, then displays, AirPlay and virtual devices.
    private mutating func insert(_ device: LadderDevice) {
        let index = devices.firstIndex { $0.kind.rawValue > device.kind.rawValue } ?? devices.endIndex
        devices.insert(device, at: index)
    }
}
