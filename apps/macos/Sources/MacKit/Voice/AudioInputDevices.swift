import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

/// Input audio devices discovered from CoreAudio, and best-effort selection on
/// an `AVAudioEngine` input node.
///
/// Discovery never prompts, never records and returns an empty list when the
/// system has no input devices (for example in checks or on a headless Mac).
public enum AudioInputDevices {
    public struct Device: Identifiable, Equatable, Sendable {
        public let uid: String
        public let name: String
        public let isDefault: Bool

        public var id: String { uid }

        public init(uid: String, name: String, isDefault: Bool) {
            self.uid = uid
            self.name = name
            self.isDefault = isDefault
        }
    }

    /// All devices that expose at least one input stream. The system default
    /// input is marked and listed first; duplicate or unnamed UIDs are dropped.
    public static func list() -> [Device] {
        let defaultID = defaultInputDeviceID()
        var devices: [Device] = []
        var seen = Set<String>()
        for id in allDeviceIDs() {
            guard hasInputStreams(id) else { continue }
            guard let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID), !uid.isEmpty else {
                continue
            }
            guard seen.insert(uid).inserted else { continue }
            let name = stringProperty(id, selector: kAudioObjectPropertyName) ?? uid
            devices.append(Device(uid: uid, name: name, isDefault: id == defaultID))
        }
        return devices.sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    /// CoreAudio device ID for a persisted UID.
    public static func deviceID(forUID uid: String) -> AudioDeviceID? {
        let trimmed = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for id in allDeviceIDs() where hasInputStreams(id) {
            if let value = stringProperty(id, selector: kAudioDevicePropertyDeviceUID), value == trimmed {
                return id
            }
        }
        return nil
    }

    /// Points the engine's input audio unit at the stored device before its
    /// tap is installed. An empty UID keeps the system default. Returns false
    /// when the UID is unknown or CoreAudio rejects the device, so the caller
    /// can fall back to the default input with a visible reason.
    @MainActor
    public static func apply(uid: String, to engine: AVAudioEngine) -> Bool {
        let trimmed = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        guard let deviceID = deviceID(forUID: trimmed) else { return false }
        guard let unit = engine.inputNode.audioUnit else { return false }
        var value = deviceID
        let status = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &value,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        return status == noErr
    }

    // MARK: CoreAudio helpers

    private static func allDeviceIDs() -> [AudioDeviceID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size
        ) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        var dataSize = size
        let status = ids.withUnsafeMutableBufferPointer { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return -1 }
            return AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                0,
                nil,
                &dataSize,
                base
            )
        }
        guard status == noErr else { return [] }
        return Array(ids.prefix(Int(dataSize) / MemoryLayout<AudioDeviceID>.size))
    }

    private static func defaultInputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr else { return nil }
        return deviceID
    }

    private static func hasInputStreams(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr else {
            return false
        }
        return size > 0
    }

    private static func stringProperty(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, pointer)
        }
        guard status == noErr else { return nil }
        return value as String
    }
}
