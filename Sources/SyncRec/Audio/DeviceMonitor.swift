import CoreAudio
import Foundation

/// Watches `kAudioHardwarePropertyDefaultOutputDevice` for changes (user
/// switches speakers/headphones, a Bluetooth device connects or drops) and
/// notifies the recording controller after a short debounce — macOS often
/// fires this property multiple times in quick succession during a single
/// route change.
final class DeviceMonitor: @unchecked Sendable {
    private let logger = Log.logger("DeviceMonitor")
    private let monitorQueue = DispatchQueue(label: "com.syncrec.devicemonitor")
    private var debounceWorkItem: DispatchWorkItem?
    private var isListening = false

    // AudioObjectRemovePropertyListenerBlock only unregisters if handed the
    // SAME block reference passed to Add — a fresh closure literal at stop()
    // time silently fails to remove anything. Keep the block alive here.
    private var listenerBlock: AudioObjectPropertyListenerBlock?

    var onDefaultOutputDeviceChanged: (() -> Void)?

    private var propertyAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    func start() {
        guard !isListening else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleDebounced()
        }
        listenerBlock = block
        let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, monitorQueue, block)
        if status == noErr {
            isListening = true
        } else {
            logger.error("Failed to add default output device listener: \(status)")
        }
    }

    func stop() {
        guard isListening, let block = listenerBlock else { return }
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        let status = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, monitorQueue, block)
        if status != noErr {
            logger.warning("Failed to remove default output device listener: \(status)")
        }
        listenerBlock = nil
        isListening = false
    }

    private func scheduleDebounced() {
        debounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.onDefaultOutputDeviceChanged?()
        }
        debounceWorkItem = item
        monitorQueue.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    deinit {
        debounceWorkItem?.cancel()
    }
}
