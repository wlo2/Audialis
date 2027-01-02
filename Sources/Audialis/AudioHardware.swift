import AudioToolbox
import CoreAudio
import Foundation

/// Thin access to Core Audio object properties.
struct AudioObject: Hashable {
    let id: AudioObjectID

    static let system = AudioObject(id: AudioObjectID(kAudioObjectSystemObject))

    typealias Scope = AudioObjectPropertyScope
    static let output = kAudioObjectPropertyScopeOutput
    static let input = kAudioObjectPropertyScopeInput
    static let global = kAudioObjectPropertyScopeGlobal

    static func address(_ selector: AudioObjectPropertySelector, _ scope: Scope) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    func has(_ selector: AudioObjectPropertySelector, _ scope: Scope = global) -> Bool {
        var address = Self.address(selector, scope)
        return AudioObjectHasProperty(id, &address)
    }

    func isSettable(_ selector: AudioObjectPropertySelector, _ scope: Scope = global) -> Bool {
        var address = Self.address(selector, scope)
        var settable: DarwinBoolean = false
        return AudioObjectHasProperty(id, &address)
            && AudioObjectIsPropertySettable(id, &address, &settable) == noErr && settable.boolValue
    }

    /// For plain numeric values; `empty` gives the type.
    func get<T: Numeric & BitwiseCopyable>(_ selector: AudioObjectPropertySelector, _ scope: Scope = global, empty: T) -> T? {
        var address = Self.address(selector, scope)
        var value = empty
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    func uint32(_ selector: AudioObjectPropertySelector, _ scope: Scope = global) -> UInt32? {
        get(selector, scope, empty: UInt32(0))
    }

    @discardableResult
    func set<T: Numeric & BitwiseCopyable>(_ selector: AudioObjectPropertySelector, _ scope: Scope = global, to value: T) -> OSStatus {
        var address = Self.address(selector, scope)
        var value = value
        return AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<T>.size), &value)
    }

    func string(_ selector: AudioObjectPropertySelector, _ scope: Scope = global) -> String? {
        var address = Self.address(selector, scope)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<CFString?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    func list<T: Numeric & BitwiseCopyable>(_ selector: AudioObjectPropertySelector, _ scope: Scope = global, empty: T) -> [T] {
        var address = Self.address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var values = [T](repeating: empty, count: Int(size) / MemoryLayout<T>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &values) == noErr else { return [] }
        return Array(values.prefix(Int(size) / MemoryLayout<T>.size))
    }

    /// Looks up an object by a string, such as a device by its UID.
    static func translate(_ selector: AudioObjectPropertySelector, _ string: String) -> AudioObject? {
        var address = address(selector, global)
        var qualifier = string as CFString
        var result = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &qualifier) {
            AudioObjectGetPropertyData(system.id, &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &result)
        }
        return status == noErr && result != kAudioObjectUnknown ? AudioObject(id: result) : nil
    }

    func listen(_ selector: AudioObjectPropertySelector, _ scope: Scope = global, on queue: DispatchQueue,
                _ handler: @escaping () -> Void) -> AudioListener {
        AudioListener(object: self, address: Self.address(selector, scope), queue: queue, handler: handler)
    }
}

/// Listens for as long as it is kept.
final class AudioListener {
    private let object: AudioObject
    private var address: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private let block: AudioObjectPropertyListenerBlock

    init(object: AudioObject, address: AudioObjectPropertyAddress, queue: DispatchQueue, handler: @escaping () -> Void) {
        self.object = object
        self.address = address
        self.queue = queue
        block = { _, _ in handler() }
        AudioObjectAddPropertyListenerBlock(object.id, &self.address, queue, block)
    }

    deinit {
        AudioObjectRemovePropertyListenerBlock(object.id, &address, queue, block)
    }
}

struct OutputDevice: Equatable {
    let object: AudioObject
    let ladder: LadderDevice

    var uid: String { ladder.uid }
    var volumeKey: String { LadderDevice.withoutPort(uid) }

    /// Everything that can play sound and that macOS would offer as an output, except Audialis itself.
    static func connected() -> [OutputDevice] {
        AudioObject.system.list(kAudioHardwarePropertyDevices, empty: AudioObjectID(0)).compactMap { id in
            let object = AudioObject(id: id)
            guard !object.list(kAudioDevicePropertyStreams, AudioObject.output, empty: AudioObjectID(0)).isEmpty,
                  object.uint32(kAudioDevicePropertyDeviceCanBeDefaultDevice, AudioObject.output) == 1,
                  (object.uint32(kAudioDevicePropertyIsHidden) ?? 0) == 0,
                  let uid = object.string(kAudioDevicePropertyDeviceUID), uid != AudialisDriver.deviceUID,
                  let name = object.string(kAudioObjectPropertyName)
            else { return nil }
            let kind = kind(uid: uid, name: name, transport: object.uint32(kAudioDevicePropertyTransportType) ?? 0)
            return OutputDevice(object: object, ladder: LadderDevice(uid: uid, name: name, kind: kind))
        }
    }

    static func kind(uid: String, name: String, transport: UInt32) -> DeviceKind {
        let lowercased = name.lowercased()
        let looksWorn = ["headphone", "headset", "airpods", "earpods", "buds", "earphone"].contains(where: lowercased.contains)
        if looksWorn || uid == "BuiltInHeadphoneOutputDevice" { return .headphones }
        switch transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return .headphones
        case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypeFireWire,
             kAudioDeviceTransportTypePCI: return .external
        case kAudioDeviceTransportTypeBuiltIn: return .builtIn
        default: return .other
        }
    }

    static var systemDefault: String? { uid(of: kAudioHardwarePropertyDefaultOutputDevice) }
    /// Where macOS plays alert sounds.
    static var alertDevice: String? { uid(of: kAudioHardwarePropertyDefaultSystemOutputDevice) }

    private static func uid(of selector: AudioObjectPropertySelector) -> String? {
        AudioObject.system.uint32(selector).flatMap { AudioObject(id: $0).string(kAudioDevicePropertyDeviceUID) }
    }

    static func makeSystemDefault(_ object: AudioObject) {
        AudioObject.system.set(kAudioHardwarePropertyDefaultOutputDevice, to: object.id)
    }

    static func makeAlertDevice(_ object: AudioObject) {
        AudioObject.system.set(kAudioHardwarePropertyDefaultSystemOutputDevice, to: object.id)
    }
}
