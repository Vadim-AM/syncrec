import SwiftUI

/// Level meter on a decibel scale. Linear peaks of normal speech (~0.05–0.3)
/// sit almost at zero on a linear bar and the meter looks dead, so map
/// 20·log10(peak) from −50 dB…0 dB onto 0…1 instead.
struct LevelMeterView: View {
    var label: String
    var level: Float

    private var normalized: Double {
        guard level > 0.0001 else { return 0 }
        let db = 20 * log10(Double(level))
        return min(max((db + 50) / 50, 0), 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.12))
                    if normalized > 0 {
                        Capsule()
                            .fill(normalized > 0.98 ? Color.red : Color.accentColor)
                            .frame(width: max(4, geo.size.width * normalized))
                            .animation(.linear(duration: 0.1), value: normalized)
                    }
                }
            }
            .frame(height: 6)
        }
    }
}
