import Foundation

struct AppVolume: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    var path: String?
    /// Slider position, 0...1.
    var volume: Double = 1
    var muted = false

    /// Muted, or set to anything the panel doesn't show as 100%.
    var isAdjusted: Bool {
        muted || (volume * 100).rounded() != 100
    }

    var gain: Float {
        muted ? 0 : Self.gain(forSlider: volume)
    }

    /// Hearing is roughly logarithmic; the cube makes the slider feel even. The driver uses the same curve.
    static func gain(forSlider value: Double) -> Float {
        Float(pow(min(max(value, 0), 1), 3))
    }
}

/// Apps that have played sound, with their volumes. Pure logic, no Core Audio.
struct AppVolumes: Codable, Equatable {
    private(set) var apps: [AppVolume] = []
    /// Bundle IDs of processes that play for an app, such as QuickLookUIService for Finder.
    private(set) var helpers: [String: Set<String>] = [:]

    func gain(for appID: String) -> Float {
        apps.first { $0.id == appID }?.gain ?? 1
    }

    var adjusted: Set<String> {
        Set(apps.filter(\.isAdjusted).map(\.id))
    }

    /// The given apps first, then the rest, both by name.
    func listed(first: Set<String>) -> [AppVolume] {
        apps.filter { first.contains($0.id) } + apps.filter { !first.contains($0.id) }
    }

    /// True when the app is new to the list.
    @discardableResult
    mutating func played(_ app: AppIdentity) -> Bool {
        if let index = apps.firstIndex(where: { $0.id == app.id }) {
            apps[index].name = app.name
            apps[index].path = app.path
            return false
        }
        apps.append(AppVolume(id: app.id, name: app.name, path: app.path))
        apps.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return true
    }

    /// True when this is news.
    mutating func learn(helper: String, playsFor appID: String) -> Bool {
        guard !helper.isEmpty else { return false }
        return helpers[helper, default: []].insert(appID).inserted
    }

    mutating func update(_ id: String, _ change: (inout AppVolume) -> Void) {
        guard let index = apps.firstIndex(where: { $0.id == id }) else { return }
        change(&apps[index])
    }

    mutating func remove(_ id: String) {
        apps.removeAll { $0.id == id }
    }

    /// What a new process starts with before its app is known. Some helpers serve several apps; the
    /// quietest wins, because a moment too quiet is better than a blast.
    var startingGains: [String: Float] {
        helpers.mapValues { owners in owners.map(gain(for:)).min() ?? 1 }
    }
}
