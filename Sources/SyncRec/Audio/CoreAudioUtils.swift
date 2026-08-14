import AppKit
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

    /// `kAudioHardwarePropertyDefaultInputDevice` — the system-wide default
    /// input device (matches Sound settings "Input"), used as a tie-breaker
    /// by `autoSelectInputDevice()`.
    static func defaultInputDeviceID() -> AudioDeviceID? {
        let id: AudioDeviceID = readAudioObjectProperty(
            AudioObjectID(kAudioObjectSystemObject),
            selector: kAudioHardwarePropertyDefaultInputDevice,
            defaultValue: AudioDeviceID(kAudioObjectUnknown)
        )
        return id == kAudioObjectUnknown ? nil : id
    }

    static func deviceUID(_ id: AudioDeviceID) -> String? {
        readString(id, selector: kAudioDevicePropertyDeviceUID)
    }

    /// `kAudioObjectPropertyName` — human-readable device name shown in the
    /// Settings picker and, once resolved, under the mic level meter.
    static func deviceName(_ id: AudioDeviceID) -> String? {
        readString(id, selector: kAudioObjectPropertyName)
    }

    static func transportType(_ id: AudioDeviceID) -> UInt32 {
        readAudioObjectProperty(id, selector: kAudioDevicePropertyTransportType, defaultValue: 0)
    }

    /// `kAudioDevicePropertyDeviceIsRunningSomewhere` — true while some
    /// process (ours or anyone else's, e.g. Discord/Zoom/Teams) has this
    /// device open. On a live call this is how we spot the mic the user is
    /// actually talking into.
    static func isRunningSomewhere(_ id: AudioDeviceID) -> Bool {
        let value: UInt32 = readAudioObjectProperty(id, selector: kAudioDevicePropertyDeviceIsRunningSomewhere, defaultValue: 0)
        return value != 0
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
            guard transportType(id) == kAudioDeviceTransportTypeBuiltIn else { continue }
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
            return (id, uid, deviceName(id) ?? "Unknown")
        }
    }

    /// Transport types excluded from auto-selection candidates:
    /// - `Aggregate` — our own private tap-aggregate (`SystemAudioCapture`)
    ///   exposes an input stream and can be running; without this exclusion
    ///   auto-select could pick up its own system-audio tap as "the mic".
    /// - `Virtual` — software loopback devices, never a real microphone.
    /// - `ContinuityCaptureWired`/`ContinuityCaptureWireless` — iPhone/iPad
    ///   used as a mic via Continuity Camera. Confirmed present in the
    ///   CoreAudio SDK headers (AudioHardwareBase.h), so no name-based
    ///   ("iPhone"/"iPad" in kAudioObjectPropertyName) fallback is needed.
    private static func isExcludedFromAutoSelect(_ transport: UInt32) -> Bool {
        switch transport {
        case kAudioDeviceTransportTypeAggregate,
             kAudioDeviceTransportTypeVirtual,
             kAudioDeviceTransportTypeContinuityCaptureWired,
             kAudioDeviceTransportTypeContinuityCaptureWireless:
            return true
        default:
            return false
        }
    }

    /// Picks the microphone the user is actually talking into, for
    /// `micDeviceUID == nil` ("Авто"). Ladder:
    ///
    /// 1. Candidates = devices with input streams, minus excluded transports
    ///    (see `isExcludedFromAutoSelect`).
    /// 2. Among candidates, devices reported `IsRunningSomewhere` are
    ///    actively captured right now — on a live call that's the mic
    ///    selected in Discord/Zoom/the Телемост tab.
    ///    - Exactly one running -> it.
    ///    - Several running -> prefer the system default input if it's one
    ///      of them, else the built-in mic if it's one of them, else the
    ///      first running device.
    /// 3. Nobody running (recording started before the call rang in) ->
    ///    built-in mic. Deliberately NOT the default input here: default
    ///    could be an AirPods mic, and grabbing a Bluetooth mic alone forces
    ///    the AirPods A2DP->HFP handoff, degrading the whole system's audio
    ///    quality. Once a call is live, HFP is already engaged by the call
    ///    itself, so step 2 doesn't have this problem.
    /// 4. No built-in mic (unusual hardware) -> default input if it's a
    ///    candidate, else the first candidate, else nil.
    static func autoSelectInputDevice() -> (id: AudioDeviceID, uid: String, name: String)? {
        let candidates = allDeviceIDs().filter { hasInputStreams($0) && !isExcludedFromAutoSelect(transportType($0)) }
        guard !candidates.isEmpty else { return nil }

        func describe(_ id: AudioDeviceID) -> (id: AudioDeviceID, uid: String, name: String)? {
            guard let uid = deviceUID(id) else { return nil }
            return (id, uid, deviceName(id) ?? "Unknown")
        }

        let running = candidates.filter(isRunningSomewhere)
        if running.count == 1 {
            return describe(running[0])
        }
        if running.count > 1 {
            if let defaultID = defaultInputDeviceID(), running.contains(defaultID) {
                return describe(defaultID)
            }
            if let builtIn = findBuiltInInputDevice(), running.contains(builtIn.id) {
                return describe(builtIn.id)
            }
            return describe(running[0])
        }

        if let builtIn = findBuiltInInputDevice() {
            return describe(builtIn.id)
        }
        if let defaultID = defaultInputDeviceID(), candidates.contains(defaultID) {
            return describe(defaultID)
        }
        return describe(candidates[0])
    }

    // MARK: - Process objects (call detection)

    /// `kAudioHardwarePropertyProcessObjectList` on the system object — every
    /// client process (ours and everyone else's) currently connected to the
    /// HAL, as AudioObjectIDs of the Process class (macOS 14.4+).
    private static func processObjectIDs() -> [AudioObjectID] {
        readAudioObjectIDArray(AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyProcessObjectList)
    }

    private static func processPID(_ id: AudioObjectID) -> pid_t {
        readAudioObjectProperty(id, selector: kAudioProcessPropertyPID, defaultValue: pid_t(0))
    }

    private static func processBundleID(_ id: AudioObjectID) -> String? {
        readString(id, selector: kAudioProcessPropertyBundleID)
    }

    /// `kAudioProcessPropertyIsRunningInput` — true while this process has at
    /// least one active input stream, regardless of which device it's using.
    private static func processIsRunningInput(_ id: AudioObjectID) -> Bool {
        let value: UInt32 = readAudioObjectProperty(id, selector: kAudioProcessPropertyIsRunningInput, defaultValue: 0)
        return value != 0
    }

    /// Client processes (excluding SyncRec itself) actively capturing
    /// microphone input right now, via Core Audio process objects. Used by
    /// `CallDetector` to spot a live call — unlike device-level
    /// `isRunningSomewhere`, this stays accurate even while SyncRec's own
    /// recording already holds the same input device open.
    static func activeInputProcesses() -> [(pid: pid_t, bundleID: String?)] {
        let ownPID = getpid()
        return processObjectIDs().compactMap { id in
            let pid = processPID(id)
            guard pid != 0, pid != ownPID else { return nil }
            guard processIsRunningInput(id) else { return nil }
            return (pid, processBundleID(id))
        }
    }

    /// Best-effort human-readable app name for a detected call: the running
    /// application's localized name if we can resolve the PID, else the last
    /// dot-separated component of the bundle ID (e.g. "zoom.us" from
    /// "us.zoom.xos").
    static func appName(forPID pid: pid_t, bundleID: String?) -> String? {
        if let app = NSRunningApplication(processIdentifier: pid), let name = app.localizedName {
            return name
        }
        guard let bundleID, let last = bundleID.split(separator: ".").last else { return nil }
        return String(last)
    }
}
