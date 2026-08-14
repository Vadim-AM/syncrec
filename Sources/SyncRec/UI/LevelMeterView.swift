import SwiftUI

/// Level meter: a plain linear fill proportional to the current peak level,
/// no animation flourishes.
struct LevelMeterView: View {
    var label: String
    var level: Float

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            ProgressView(value: Double(min(max(level, 0), 1)))
                .progressViewStyle(.linear)
        }
    }
}
