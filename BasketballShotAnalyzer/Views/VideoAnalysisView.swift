import AVKit
import PhotosUI
import SwiftUI

/// 사진첩 영상을 1배속으로 실시간 재생하면서 `LiveShotAnalyzer`로 궤적·입사각·골 판정을 테스트하는 화면.
struct VideoAnalysisView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var vm = ShotAnalysisViewModel()
    @State private var selectedItem: PhotosPickerItem?
    @State private var isSelectingRim = false

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                HStack(spacing: 14) {
                    videoPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(Color.white.opacity(0.14), lineWidth: 1)
                        )

                    controlPane
                        .frame(width: min(335, geo.size.width * 0.43))
                }
                .padding(12)
            }
            .background(HUD.background.ignoresSafeArea())
            .navigationTitle("앨범 영상 실시간 분석")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("닫기") {
                        vm.stopAll()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    PhotosPicker(selection: $selectedItem, matching: .videos) {
                        Label("영상 선택", systemImage: "photo.on.rectangle.angled")
                    }
                }
            }
            .onChange(of: selectedItem) { _, newItem in
                isSelectingRim = false
                Task { await vm.load(item: newItem) }
            }
            .onChange(of: vm.rim) { _, updated in
                if isSelectingRim { vm.syncManualRim(updated) }
            }
            .onDisappear { vm.stopAll() }
        }
        .preferredColorScheme(.dark)
        .tint(HUD.orange)
    }

    // MARK: - 좌측: 실시간 비디오 HUD 뷰포트

    @ViewBuilder
    private var videoPane: some View {
        if let player = vm.player, let video = vm.video {
            VideoPreview(
                player: player,
                videoSize: video.displaySize,
                rim: $vm.rim,
                liveBallPoints: vm.liveBallPoints,
                activeShot: vm.activeShot,
                isSelectingRim: $isSelectingRim
            )
        } else {
            VStack(spacing: 12) {
                Image(systemName: "film.stack")
                    .font(.system(size: 40))
                    .foregroundStyle(HUD.orange)
                Text("사진첩에서 농구 슈팅 영상을 선택하세요")
                    .font(HUD.font(17, .bold))
                    .foregroundStyle(Color.white)
                Text("영상이 실시간으로 재생되면서 라이브 카메라와 똑같이\n공 궤적 · 입사각 · 중력(g) 검증 · 골/노골 판정이 즉시 표시됩니다.")
                    .font(.caption)
                    .foregroundStyle(HUD.dim)
                    .multilineTextAlignment(.center)
                PhotosPicker(selection: $selectedItem, matching: .videos) {
                    Label("사진첩에서 영상 선택", systemImage: "plus.circle.fill")
                        .font(HUD.font(15, .heavy))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(HUD.orange)
                        .clipShape(Capsule())
                }
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.opacity(0.6))
        }
    }

    // MARK: - 우측: 모델 전환 · 재생 · 현재 슛 · 누적 슛 로그 (1-B + 2-A)

    private var controlPane: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 10) {
                modelAndTelemetryCard
                playbackControls

                if let error = vm.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(HUD.orange)
                        .hudPanel(tint: HUD.orange)
                }

                currentShotCard
                cumulativeLogCard
            }
            .padding(.bottom, 14)
        }
    }

    private var modelAndTelemetryCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HUDHeader(title: "AI MODEL · LIVE TELEMETRY")
            Picker("모델 해상도", selection: Binding(
                get: { vm.modelVariant },
                set: { vm.setModelVariant($0) }
            )) {
                Text("640px (고속)").tag(Arc45ModelVariant.fast640)
                Text("960px (고정밀)").tag(Arc45ModelVariant.accurate960)
            }
            .pickerStyle(.segmented)

            HStack {
                metricCell("MODEL", vm.telemetry.variant.shortLabel, color: HUD.gold)
                Spacer()
                metricCell(
                    "LIVE FPS",
                    String(format: "%.0f fps", vm.telemetry.effectiveFPS),
                    color: vm.telemetry.effectiveFPS >= 45 ? HUD.cyan : HUD.orange
                )
                Spacer()
                metricCell("LATENCY", String(format: "%.1f ms", vm.telemetry.inferenceMs), color: .white)
            }
        }
        .hudPanel(tint: HUD.gold)
    }

    private var playbackControls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    isSelectingRim = false
                    vm.togglePlayPause()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                        Text(vm.isPlaying ? "일시정지" : "실시간 재생 분석")
                    }
                    .font(HUD.font(14, .heavy))
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(vm.video != nil ? HUD.orange : Color.gray.opacity(0.4))
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
                .disabled(vm.video == nil || vm.isLoading)

                Button {
                    isSelectingRim = false
                    vm.replayFromStart()
                } label: {
                    Label("처음부터", systemImage: "arrow.counterclockwise")
                        .font(HUD.font(12, .bold))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 40)
                        .background(Color.white.opacity(0.10))
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
                .disabled(vm.video == nil || vm.isLoading)
            }

            if vm.video != nil {
                HStack(spacing: 8) {
                    Button {
                        if !isSelectingRim { vm.enableManualRimIfNeeded() }
                        isSelectingRim.toggle()
                    } label: {
                        Label(isSelectingRim ? "림 지정 완료" : "림 수동 조정", systemImage: "scope")
                            .font(HUD.font(12, .bold))
                            .frame(maxWidth: .infinity, minHeight: 32)
                            .background(isSelectingRim ? HUD.cyan.opacity(0.25) : Color.white.opacity(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .foregroundStyle(Color.white)

                    if vm.isManualRim {
                        Button("자동 림") {
                            isSelectingRim = false
                            vm.clearManualRim()
                        }
                        .font(HUD.font(12, .bold))
                        .foregroundStyle(HUD.dim)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 32)
                        .background(Color.white.opacity(0.06))
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                }
            }
        }
    }

    private var currentShotCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                HUDHeader(title: "CURRENT SHOT")
                Spacer()
                if let shot = vm.activeShot {
                    Text(shot.made ? "GOAL" : "MISS")
                        .font(HUD.font(12, .black))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background(shot.made ? ShotColor.made : ShotColor.miss)
                        .clipShape(Capsule())
                }
            }

            if let shot = vm.activeShot {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(String(format: "%.1f°", shot.measuredEntryAngle))
                        .font(HUD.font(36, .black).monospacedDigit())
                        .foregroundStyle(HUD.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(shot.feedback.title)
                            .font(HUD.font(14, .heavy))
                            .foregroundStyle(Color.white)
                        Text(String(format: "목표 45° 대비 %+.1f°", shot.difference))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(HUD.gold)
                    }
                }

                if let gErr = shot.gravityErrorPercent, let gValid = shot.gravityValid {
                    HStack(spacing: 5) {
                        Image(systemName: gValid ? "checkmark.seal.fill" : "exclamationmark.circle.fill")
                            .foregroundStyle(gValid ? HUD.cyan : HUD.orange)
                        Text(String(format: "중력(g) 오차 %.1f%% · %@", gErr, gValid ? "물리 검증 통과" : "스케일/각도 주의"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(gValid ? HUD.cyan : HUD.orange)
                    }
                }

                if let decision = shot.goalDecision {
                    Text(decision.debugSummary)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.88))
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.white.opacity(0.06))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            } else {
                Text(vm.liveBallPoints.count >= 2 ? "공 궤적 실시간 추적 중..." : "영상 재생 중 슛이 감지되면 즉시 결과가 표시되며 다음 슛 전까지 유지됩니다.")
                    .font(.caption)
                    .foregroundStyle(HUD.dim)
            }
        }
        .hudPanel(tint: vm.activeShot?.made == true ? ShotColor.made : HUD.orange)
    }

    private var cumulativeLogCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HUDHeader(title: "LIVE SHOT LOG")
            HStack {
                metricCell("SHOTS", "\(vm.shots.count)", color: .white)
                Spacer()
                metricCell("GOAL", "\(vm.madeCount)", color: ShotColor.made)
                Spacer()
                metricCell("AVG", vm.averageAngle.map { String(format: "%.1f°", $0) } ?? "–", color: HUD.gold)
            }

            if !vm.shots.isEmpty {
                DottedLine()
                VStack(spacing: 6) {
                    ForEach(Array(vm.shots.enumerated()), id: \.offset) { idx, shot in
                        Button {
                            vm.focusShot(at: idx)
                        } label: {
                            HStack(spacing: 8) {
                                Text("\(idx + 1)번")
                                    .font(HUD.font(12, .bold))
                                    .foregroundStyle(HUD.dim)
                                    .frame(width: 30, alignment: .leading)
                                Text(String(format: "%.1f°", shot.measuredEntryAngle))
                                    .font(HUD.font(14, .heavy).monospacedDigit())
                                    .foregroundStyle(Color.white)
                                Spacer()
                                Text(shot.made ? "GOAL" : "MISS")
                                    .font(HUD.font(11, .black))
                                    .foregroundStyle(shot.made ? ShotColor.made : ShotColor.miss)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(vm.activeShot == shot ? Color.white.opacity(0.12) : Color.white.opacity(0.04))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .hudPanel(tint: HUD.cyan)
    }

    private func metricCell(_ title: String, _ value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(HUD.font(10, .bold))
                .foregroundStyle(HUD.dim)
            Text(value)
                .font(HUD.font(15, .heavy).monospacedDigit())
                .foregroundStyle(color)
        }
    }
}
