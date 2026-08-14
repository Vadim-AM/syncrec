import CoreAudio
import Foundation

/// Low-level Core Audio helpers: generic AudioObject property reads plus the
/// handful of device lookups SyncRec needs (default output, built-in mic,
/// UID <-> AudioDeviceID translation). Modeled after AudioCap's
/// CoreAudioUtils.swift, exposed as free functions so call sites stay
/// explicit about which object they're reading.
enum CoreAudioUtils {

    // MARK: - Generic property access

    /// Reads a fixed-size Core Audio property of type `T` from `objectID`.
    /// Two-step dance (size probe, then data fetch) is required because
    /// AudioObjectGetPropertyData refuses to guess the caller's buffer size.
    static func readAudioObjectProperty<T>(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
        defaultValue: T
    ) -> T {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &size)
        guard status == noErr, size > 0 else { return defaultValue }

        var value = defaultValue
        status = withUnsafeMutablePointer(to: &value) { ptr in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, ptr)
        }
        return status == noErr ? value : defaultValue
    }

    /// Reads a variable-length array of AudioObjectIDs (device lists, stream lists).
    static func readAudioObjectIDArray(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &size)
        guard status == noErr, size > 0 else { return [] }

        var values = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown), count: Int(size) / MemoryLayout<AudioObjectID>.size)
        status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &values)
        return status == noErr ? values : []
    }

    /// Reads a CFString property (device UID, device name, ...) as a Swift String.
    static func readString(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> String? {
        let value: CFString = readAudioObjectProperty(objectID, selector: selector, scope: scope, element: element, defaultValue: "" as CFString)
        let string = value as String
        return string.isEmpty ? nil : string
    }

    // MARK: - Concrete lookups

    /// `kAudioHardwarePropertyDefaultOutputDevice` on the system object — the
    /// user-selected default output device (matches what appears selected in
    /// Sound settings), as opposed to `...DefaultSystemOutputDevice` which
    /// tracks system alert sounds specifically.
    static func defaultOutputDeviceID() -> AudioDeviceID? {
        let id: AudioDeviceID = readAudioObjectProperty(
            AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultOutputDevice,
            defaultValue: AudioDeviceID(kAudioObjectUnknown)
        )
        return id == kAudioObjectUnknown ? nil : id
    }

    static func deviceUID(_ id: AudioDeviceID) -> String? {
        readString(id, selector: kAudioDevicePropertyDeviceUID)
    }

    /// Translates a persistent device UID back to a live AudioDeviceID via
    /// `kAudioHardwarePropertyTranslateUIDToDevice`. The UID is passed as the
    /// property qualifier (CFStringRef), not the property data.
    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfUID = uid as CFString
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { uidPtr -> OSStatus in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                uidPtr,
                &size,
                &deviceID
            )
        }
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    private static func allDeviceIDs() -> [AudioDeviceID] {
        readAudioObjectIDArray(AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDevices)
    }

    private static func hasInputStreams(_ id: AudioDeviceID) -> Bool {
        !readAudioObjectIDArray(id, selector: kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput).isEmpty
    }

    /// First built-in device (transport type Built-In) that exposes input
    /// streams — the Mac's internal microphone.
    static func findBuiltInInputDevice() -> (id: AudioDeviceID, uid: String)? {
        for id in allDeviceIDs() {
            let transportType: UInt32 = readAudioObjectProperty(id, selector: kAudioDevicePropertyTransportType, defaultValue: 0)
            guard transportType == kAudioDeviceTransportTypeBuiltIn else { continue }
            guard hasInputStreams(id) else { continue }
            guard let uid = deviceUID(id) else { continue }
            return (id, uid)
        }
        return nil
    }

    /// All devices with at least one input stream, for the Settings mic picker.
    static func listInputDevices() -> [(id: AudioDeviceID, uid: String, name: String)] {
        allDeviceIDs().compactMap { id in
            guard hasInputStreams(id), let uid = deviceUID(id) else { return nil }
            let name = readString(id, selector: kAudioObjectPropertyName) ?? "Unknown"
            return (id, uid, name)
        }
    }
}
