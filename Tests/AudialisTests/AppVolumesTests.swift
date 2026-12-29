import Foundation
import Testing
@testable import Audialis

private let finder = AppIdentity(id: "com.apple.finder", name: "Finder", path: nil)
private let safari = AppIdentity(id: "com.apple.Safari", name: "Safari", path: nil)

@Test func appsAreListedOnceAndKeepTheirVolume() throws {
    var volumes = AppVolumes()
    let isNew = [volumes.played(safari), volumes.played(finder)]
    volumes.update(finder.id) { $0.volume = 0.5 }
    let isNewAgain = volumes.played(finder)
    #expect(isNew == [true, true] && !isNewAgain)
    #expect(volumes.apps.map(\.name) == ["Finder", "Safari"])

    let restored = try JSONDecoder().decode(AppVolumes.self, from: JSONEncoder().encode(volumes))
    #expect(restored.gain(for: finder.id) == 0.125)
    #expect(restored.gain(for: "never.heard") == 1)
}

@Test func muteWinsOverVolume() {
    var volumes = AppVolumes()
    volumes.played(finder)
    volumes.update(finder.id) { $0.muted = true }
    #expect(volumes.gain(for: finder.id) == 0)
}

@Test func adjustedAppsAreListedFirst() {
    var volumes = AppVolumes()
    let zen = AppIdentity(id: "zen", name: "Zen", path: nil)
    let mail = AppIdentity(id: "mail", name: "Mail", path: nil)
    for app in [zen, safari, mail, finder] { volumes.played(app) }
    #expect(volumes.adjusted.isEmpty)
    volumes.update(zen.id) { $0.volume = 0.6 }
    volumes.update(safari.id) { $0.muted = true }
    volumes.update(mail.id) { $0.volume = 0.998 }    // shown as 100%
    #expect(volumes.listed(first: volumes.adjusted).map(\.name) == ["Safari", "Zen", "Finder", "Mail"])
}

@Test func helpersStartWithTheQuietestOfTheirApps() {
    var volumes = AppVolumes()
    volumes.played(finder)
    volumes.played(safari)
    volumes.update(finder.id) { $0.volume = 0.5 }
    let service = "com.apple.quicklook.QuickLookUIService"
    let news = [finder, finder, safari].map { volumes.learn(helper: service, playsFor: $0.id) }
    #expect(news == [true, false, true])
    #expect(volumes.startingGains == [service: 0.125])
}

@Test func nestedHelpersBelongToTheOuterApp() {
    let path = "/Applications/Signal.app/Contents/Frameworks/Signal Helper.app/Contents/MacOS/Signal Helper"
    #expect(AppIdentity.outermostBundle(of: path) == "/Applications/Signal.app")
    #expect(AppIdentity.outermostBundle(of: "/usr/bin/afplay") == nil)
}

@Test func ownProcessHasAnIdentity() {
    #expect(AppIdentity(pid: getpid()) != nil)
}
