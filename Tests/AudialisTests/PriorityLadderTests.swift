import CoreAudio
import Foundation
import Testing
@testable import Audialis

private let headphones = LadderDevice(uid: "hp", name: "External Headphones", kind: .headphones)
private let dac = LadderDevice(uid: "dac", name: "DAC", kind: .external)
private let speakers = LadderDevice(uid: "spk", name: "MacBook Air Speakers", kind: .builtIn)
private let display = LadderDevice(uid: "hdmi", name: "Display", kind: .other)

private func ladder(_ devices: LadderDevice...) -> PriorityLadder {
    var ladder = PriorityLadder()
    ladder.update(connected: devices, arrived: [], automatic: true)
    return ladder
}

@Test func newDevicesStartInASensibleOrder() {
    #expect(ladder(display, speakers, dac, headphones).devices.map(\.uid) == ["hp", "dac", "spk", "hdmi"])
}

@Test func highestConnectedDevicePlays() {
    let all = ladder(speakers, dac, headphones)
    #expect(all.choice(connected: ["spk", "dac", "hp"], automatic: true) == "hp")
    #expect(all.choice(connected: ["spk", "dac"], automatic: true) == "dac")
    #expect(all.choice(connected: ["spk"], automatic: true) == "spk")
    #expect(all.choice(connected: [], automatic: true) == nil)
}

@Test func userOrderIsKeptWhenDevicesReturn() {
    var all = ladder(speakers, dac, headphones)
    all.move(from: [1], to: 0)      // DAC above headphones
    all.update(connected: [speakers], arrived: [], automatic: true)
    all.update(connected: [speakers, headphones, dac], arrived: ["hp", "dac"], automatic: true)
    #expect(all.devices.map(\.uid) == ["dac", "hp", "spk"])
    #expect(all.choice(connected: ["spk", "dac", "hp"], automatic: true) == "dac")
}

@Test func moveMatchesSwiftUISemantics() {
    var all = ladder(headphones, dac, speakers, display)
    all.move(from: [0], to: 3)
    #expect(all.devices.map(\.uid) == ["dac", "spk", "hp", "hdmi"])
    all.move(from: [3], to: 0)
    #expect(all.devices.map(\.uid) == ["hdmi", "dac", "spk", "hp"])
}

@Test func draggedRowLandsWhereItIsDropped() {
    func landing(_ index: Int, _ distance: Double) -> Int {
        PriorityLadder.destination(from: index, distance: distance, count: 4)
    }
    #expect(landing(1, 0.4) == 1)
    #expect(landing(1, 0.6) == 2)
    #expect(landing(2, -2) == 0)
    #expect(landing(0, 50) == 3)
    #expect(landing(3, -50) == 0)
}

@Test func disconnectedDevicesCanBeReordered() {
    var all = ladder(headphones, dac, speakers)
    all.update(connected: [speakers], arrived: [], automatic: true)
    all.move(from: [0], to: 2)
    #expect(all.devices.map(\.uid) == ["dac", "hp", "spk"])
    #expect(all.choice(connected: ["spk"], automatic: true) == "spk")
    #expect(all.choice(connected: ["spk", "hp", "dac"], automatic: true) == "dac")
}

@Test func manualPickLastsUntilSomethingBetterArrives() {
    var all = ladder(speakers, dac, headphones, display)
    let connected: Set = ["spk", "hp"]
    all.choose("spk")
    #expect(all.choice(connected: connected, automatic: true) == "spk")

    all.update(connected: [speakers, headphones, display], arrived: ["hdmi"], automatic: true)
    #expect(all.pick == "spk")      // the display ranks lower
    all.update(connected: [speakers, headphones, dac], arrived: ["dac"], automatic: true)
    #expect(all.pick == nil)
}

@Test func manualPickEndsWhenDeviceLeaves() {
    var all = ladder(speakers, dac)
    all.choose("spk")
    all.update(connected: [dac], arrived: [], automatic: true)
    #expect(all.pick == nil)
}

@Test func withoutAutomaticSwitchingArrivalsChangeNothing() {
    var all = ladder(speakers)
    all.choose("spk")
    all.update(connected: [speakers, headphones], arrived: ["hp"], automatic: false)
    #expect(all.choice(connected: ["spk", "hp"], automatic: false) == "spk")
}

@Test func devicesAreClassified() {
    func kind(_ uid: String, _ name: String, _ transport: UInt32) -> DeviceKind {
        OutputDevice.kind(uid: uid, name: name, transport: transport)
    }
    #expect(kind("BuiltInHeadphoneOutputDevice", "External Headphones", kAudioDeviceTransportTypeBuiltIn) == .headphones)
    #expect(kind("BuiltInSpeakerDevice", "MacBook Air Speakers", kAudioDeviceTransportTypeBuiltIn) == .builtIn)
    #expect(kind("x", "USB Headset", kAudioDeviceTransportTypeUSB) == .headphones)
    #expect(kind("x", "Topping D10", kAudioDeviceTransportTypeUSB) == .external)
    #expect(kind("x", "LG TV", kAudioDeviceTransportTypeHDMI) == .other)
    #expect(kind("x", "Equaliser", kAudioDeviceTransportTypeVirtual) == .other)
}
