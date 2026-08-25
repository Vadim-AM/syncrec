import Carbon.HIToolbox
import Foundation

/// Global ⌥⌘R hotkey via the Carbon Event Manager — no AppKit/SwiftUI API
/// can register a system-wide shortcut that fires while SyncRec isn't the
/// frontmost app; Carbon's `RegisterEventHotKey` still can.
final class HotKeyManager {
    private static let signature: OSType = 0x5352_4543 // 'SREC'
    private static let hotKeyID = EventHotKeyID(signature: signature, id: 1)

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?

    /// Called on the Carbon event thread — callers hop to MainActor themselves.
    var handler: (() -> Void)?

    /// Успешна ли последняя регистрация. Комбинацию мог занять кто-то другой,
    /// и раньше это оставалось тайной: коды возврата не проверялись, тумблер
    /// в настройках показывал «включено», а хоткей молча не работал.
    private(set) var lastRegistrationError: String?

    func register() {
        guard hotKeyRef == nil else { return }
        lastRegistrationError = nil

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        if eventHandlerRef == nil {
            // Только если обработчика ещё нет: повторный вызов затирал
            // `eventHandlerRef`, и предыдущий обработчик утекал навсегда.
            let installStatus = InstallEventHandler(
                GetEventDispatcherTarget(), hotKeyEventHandler, 1, &eventType, selfPtr, &eventHandlerRef
            )
            guard installStatus == noErr else {
                lastRegistrationError = "не удалось поставить обработчик событий (\(installStatus))"
                Log.file("hotkey", lastRegistrationError ?? "")
                return
            }
        }

        let status = RegisterEventHotKey(
            UInt32(kVK_ANSI_R),
            UInt32(cmdKey | optionKey),
            Self.hotKeyID,
            GetEventDispatcherTarget(),
            0,
            &hotKeyRef
        )
        if status != noErr {
            hotKeyRef = nil
            lastRegistrationError = status == OSStatus(eventHotKeyExistsErr)
                ? "⌥⌘R уже занята другим приложением"
                : "не удалось зарегистрировать ⌥⌘R (\(status))"
            Log.file("hotkey", lastRegistrationError ?? "")
        }
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    /// Called from the C callback below once it's confirmed this is our hotkey.
    fileprivate func fireIfMatching(_ event: EventRef?) {
        guard let event else { return }
        var hkID = EventHotKeyID()
        GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hkID
        )
        guard hkID.signature == Self.signature, hkID.id == Self.hotKeyID.id else { return }
        handler?()
    }

    deinit {
        unregister()
    }
}

/// `EventHandlerUPP` requires a plain C function (no captures) — `self`
/// travels through `userData`, set to an unretained pointer at `register()`.
private func hotKeyEventHandler(
    nextHandler: EventHandlerCallRef?,
    event: EventRef?,
    userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let userData else { return noErr }
    Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue().fireIfMatching(event)
    return noErr
}
