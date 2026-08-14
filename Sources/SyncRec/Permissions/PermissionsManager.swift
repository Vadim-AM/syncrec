import AVFoundation
import Foundation

/// Wraps microphone TCC status/prompt. System Audio Recording has no public
/// authorization query API (only a private one we deliberately avoid) — for
/// that channel we can only detect failure indirectly (tap/aggregate setup
/// errors) and point the user at the right System Settings pane.
enum PermissionsManager {
    static var microphoneStatus: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    static func requestMicrophoneAccess() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    static let microphoneDeniedHint = "Доступ к микрофону отключён. Откройте System Settings → Privacy & Security → Microphone и включите SyncRec."
    static let systemAudioDeadHint = "Системный звук недоступен. Откройте System Settings → Privacy & Security → Screen & System Audio Recording и включите SyncRec."
}
