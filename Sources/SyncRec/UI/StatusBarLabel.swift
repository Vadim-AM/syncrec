import AppKit
import SwiftUI

/// Menu bar icon + optional elapsed-time readout, switching SF Symbol by
/// recording phase.
struct StatusBarLabel: View {
    var controller: RecordingController

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: symbolName)
            if controller.phase == .recording {
                Text(formattedElapsed)
                    .monospacedDigit()
            }
        }
    }

    private var symbolName: String {
        let candidate: String
        switch controller.phase {
        case .idle, .starting:
            candidate = "waveform.circle"
        case .recording, .stopping:
            candidate = "record.circle.fill"
        case .finalizing:
            candidate = "hourglass.circle"
        }
        // Defensive: fall back to a symbol guaranteed to exist in case Apple
        // ever renames/removes one of these in a future SF Symbols catalog.
        if NSImage(systemSymbolName: candidate, accessibilityDescription: nil) != nil {
            return candidate
        }
        return "circle"
    }

    private var formattedElapsed: String {
        let total = Int(controller.elapsed)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
