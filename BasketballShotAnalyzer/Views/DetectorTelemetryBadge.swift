import SwiftUI

/// 실시간 YOLO11n 모델 해상도(640px ↔ 960px) 전환 및 Neural Engine FPS/지연시간 표시 배지.
struct DetectorTelemetryBadge: View {
    let telemetry: DetectorTelemetry
    let onToggleVariant: () -> Void

    private var fpsColor: Color {
        if telemetry.effectiveFPS >= 45 { return HUD.gold }
        if telemetry.effectiveFPS >= 28 { return HUD.cyan }
        return HUD.orange
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onToggleVariant) {
                HStack(spacing: 4) {
                    Image(systemName: "cpu")
                        .font(.system(size: 11, weight: .bold))
                    Text(telemetry.variant.shortLabel)
                        .font(HUD.font(12, .heavy))
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(HUD.dim)
                }
                .foregroundStyle(Color.black)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(telemetry.modelLoaded ? HUD.gold : HUD.orange)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)

            HStack(spacing: 6) {
                Text(String(format: "%.0f fps", telemetry.effectiveFPS))
                    .font(HUD.font(12, .heavy).monospacedDigit())
                    .foregroundStyle(fpsColor)
                Text("·")
                    .foregroundStyle(HUD.dim)
                Text(String(format: "%.1f ms", telemetry.inferenceMs))
                    .font(HUD.font(12, .bold).monospacedDigit())
                    .foregroundStyle(Color.white)

                if let gErr = telemetry.lastGravityErrorPercent,
                   let gValid = telemetry.lastGravityValid {
                    Text("·")
                        .foregroundStyle(HUD.dim)
                    Text(String(format: "g %.0f%%", gErr))
                        .font(HUD.font(11, .bold).monospacedDigit())
                        .foregroundStyle(gValid ? HUD.cyan : HUD.orange)
                }
            }
            .padding(.trailing, 4)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial)
        .background(Color.black.opacity(0.62))
        .clipShape(Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 1))
    }
}
