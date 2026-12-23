import AVKit
import SwiftUI

struct VideoPreview: View {
    let player: AVPlayer
    let videoSize: CGSize
    @Binding var rim: RimCalibration?
    let liveBallPoints: [NormalizedPoint]
    let activeShot: ShotAnalysisReport?
    @Binding var isSelectingRim: Bool

    @State private var startRimCenter: NormalizedPoint?
    @State private var startRimWidth: CGFloat?

    var body: some View {
        GeometryReader { proxy in
            let fittedRect = VideoLayout.fittedRect(in: proxy.size, videoSize: videoSize)
            ZStack {
                Color.black

                VideoPlayer(player: player)
                    .frame(width: fittedRect.width, height: fittedRect.height)
                    .position(x: fittedRect.midX, y: fittedRect.midY)
                    .allowsHitTesting(!isSelectingRim)

                // 실시간 공중 비행 궤적 (주황색)
                if liveBallPoints.count >= 2 {
                    LiveTrailOverlay(points: liveBallPoints, videoRect: fittedRect)
                        .allowsHitTesting(false)
                }

                // 슛 확정 포물선 및 HUD 태그 (다음 슛이 시작되기 전까지 유지)
                if let shot = activeShot {
                    TrajectoryOverlay(path: shot.path, videoRect: fittedRect)
                        .allowsHitTesting(false)
                    ShotTagsOverlay(shot: shot, rim: rim, videoRect: fittedRect)
                        .allowsHitTesting(false)
                }

                if let rim {
                    RimOverlay(rim: rim, videoRect: fittedRect)
                        .allowsHitTesting(false)
                }

                if isSelectingRim {
                    Color.black.opacity(0.2)
                        .allowsHitTesting(false)

                    Color.white.opacity(0.001)
                        .gesture(
                            SimultaneousGesture(
                                DragGesture()
                                    .onChanged { value in
                                        if startRimCenter == nil { startRimCenter = rim?.center }
                                        guard let startCenter = startRimCenter else { return }
                                        let dx = value.translation.width / fittedRect.width
                                        let dy = -value.translation.height / fittedRect.height
                                        if var currentRim = rim {
                                            currentRim.center = .clamped(x: startCenter.x + dx, y: startCenter.y + dy)
                                            rim = currentRim
                                        }
                                    }
                                    .onEnded { _ in startRimCenter = nil },
                                MagnificationGesture()
                                    .onChanged { value in
                                        if startRimWidth == nil { startRimWidth = rim?.widthFraction }
                                        guard let startWidth = startRimWidth else { return }
                                        if var currentRim = rim {
                                            currentRim.widthFraction = min(max(startWidth * value, 0.02), 0.20)
                                            rim = currentRim
                                        }
                                    }
                                    .onEnded { _ in startRimWidth = nil }
                            )
                        )
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { location in
                guard isSelectingRim, fittedRect.contains(location) else { return }
                let x = (location.x - fittedRect.minX) / fittedRect.width
                let y = 1 - (location.y - fittedRect.minY) / fittedRect.height
                if var currentRim = rim {
                    currentRim.center = .clamped(x: x, y: y)
                    rim = currentRim
                }
            }
            .overlay(alignment: .bottomLeading) {
                if isSelectingRim {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Image(systemName: "hand.draw")
                            Text("림 위치 지정")
                                .font(.headline)
                        }
                        Text("화면을 탭하여 철제 림 중심을 지정하거나\n드래그·핀치로 미세조정하세요.")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.8))
                    }
                    .padding(12)
                    .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
                    .foregroundStyle(.white)
                    .padding(16)
                    .allowsHitTesting(false)
                }
            }
        }
        .background(Color.black)
    }
}

private struct RimOverlay: View {
    let rim: RimCalibration
    let videoRect: CGRect

    var body: some View {
        Capsule()
            .stroke(HUD.cyan, style: StrokeStyle(lineWidth: 2.5, dash: [6, 4]))
            .frame(width: max(videoRect.width * rim.widthFraction, 18), height: 10)
            .position(
                x: videoRect.minX + videoRect.width * rim.center.x,
                y: videoRect.minY + videoRect.height * (1 - rim.center.y)
            )
            .shadow(color: HUD.cyan.opacity(0.8), radius: 5)
    }
}

private struct LiveTrailOverlay: View {
    let points: [NormalizedPoint]
    let videoRect: CGRect

    var body: some View {
        Path { drawing in
            for (i, point) in points.enumerated() {
                let pt = CGPoint(
                    x: videoRect.minX + point.x * videoRect.width,
                    y: videoRect.minY + (1 - point.y) * videoRect.height
                )
                if i == 0 { drawing.move(to: pt) } else { drawing.addLine(to: pt) }
            }
        }
        .stroke(HUD.orange, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
        .shadow(color: HUD.orange.opacity(0.8), radius: 4)
    }
}

private struct TrajectoryOverlay: View {
    let path: TrajectoryPath
    let videoRect: CGRect

    var body: some View {
        Path { drawing in
            guard let first = path.points.first else { return }
            drawing.move(to: displayPoint(for: first))
            for point in path.points.dropFirst() {
                drawing.addLine(to: displayPoint(for: point))
            }
        }
        .stroke(HUD.gold, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
        .shadow(color: HUD.gold.opacity(0.7), radius: 5)
    }

    private func displayPoint(for point: NormalizedPoint) -> CGPoint {
        CGPoint(
            x: videoRect.minX + point.x * videoRect.width,
            y: videoRect.minY + (1 - point.y) * videoRect.height
        )
    }
}

private struct ShotTagsOverlay: View {
    let shot: ShotAnalysisReport
    let rim: RimCalibration?
    let videoRect: CGRect

    private func clamped(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
        min(max(value, low), max(low, high))
    }

    var body: some View {
        let minX = videoRect.minX + 76
        let maxX = videoRect.maxX - 76
        let minY = videoRect.minY + 24
        let maxY = videoRect.maxY - 24

        ZStack {
            if let peak = shot.path.points.max(by: { $0.y < $1.y }) {
                HUDTag(text: "SHOT ARC")
                    .position(
                        x: clamped(videoRect.minX + videoRect.width * peak.x, minX, maxX),
                        y: clamped(videoRect.minY + videoRect.height * (1 - peak.y) - 20, minY, maxY)
                    )
            }
            if let rim {
                HUDTag(text: String(format: "%.1f° · %@", shot.measuredEntryAngle, shot.made ? "GOAL" : "MISS"))
                    .position(
                        x: clamped(videoRect.minX + videoRect.width * rim.center.x, minX, maxX),
                        y: clamped(videoRect.minY + videoRect.height * (1 - rim.center.y) + 26, minY, maxY)
                    )
            }
        }
    }
}
