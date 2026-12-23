import AVFoundation
import PhotosUI
import SwiftUI

/// 녹화 영상을 실시간 카메라와 동일한 방식으로 재생·분석하는 상태 관리 ViewModel.
@MainActor
final class ShotAnalysisViewModel: ObservableObject {
    @Published private(set) var video: VideoAssetInfo?
    @Published private(set) var player: AVPlayer?
    @Published private(set) var isPlaying = false
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    @Published var rim: RimCalibration?
    @Published var isManualRim = false
    @Published private(set) var liveBallPoints: [NormalizedPoint] = []
    /// 다음 슛이 시작되기 전까지 화면에 유지되는 직전 슛 분석 결과
    @Published private(set) var activeShot: ShotAnalysisReport?
    /// 실시간으로 누적되는 슛 로그 (1-B)
    @Published private(set) var shots: [ShotAnalysisReport] = []

    @Published var modelVariant: Arc45ModelVariant = .fast640
    @Published private(set) var telemetry: DetectorTelemetry

    private let engine = VideoRealtimeStreamEngine()

    var madeCount: Int { shots.filter(\.made).count }

    var averageAngle: Double? {
        guard !shots.isEmpty else { return nil }
        return shots.map(\.measuredEntryAngle).reduce(0, +) / Double(shots.count)
    }

    init() {
        telemetry = DetectorTelemetry(
            variant: engine.activeVariant,
            inferenceMs: 0,
            effectiveFPS: 0,
            modelLoaded: engine.hasModel,
            lastGravityErrorPercent: nil,
            lastGravityValid: nil
        )
        modelVariant = engine.activeVariant

        engine.onRim = { [weak self] detectedRim in
            Task { @MainActor in
                guard let self, !self.isManualRim else { return }
                self.rim = detectedRim
            }
        }
        engine.onBall = { [weak self] points in
            Task { @MainActor in
                guard let self else { return }
                self.liveBallPoints = points
                // 새 공중 슈팅 궤적이 시작되면 이전 슛 포물선을 지우고 새 궤적을 보여준다.
                if points.count >= 4, self.activeShot != nil {
                    self.activeShot = nil
                }
            }
        }
        engine.onShot = { [weak self] report in
            Task { @MainActor in
                guard let self else { return }
                self.liveBallPoints = []
                self.activeShot = report
                self.shots.append(report)
            }
        }
        engine.onTelemetry = { [weak self] stats in
            Task { @MainActor in
                self?.telemetry = stats
            }
        }
        engine.onPlaybackEnded = { [weak self] in
            Task { @MainActor in
                self?.isPlaying = false
            }
        }
    }

    // MARK: - 영상 로드 & 자동 실시간 스트리밍 시작

    func load(item: PhotosPickerItem?) async {
        guard let item else { return }
        stopAll()
        isLoading = true
        errorMessage = nil
        shots = []
        activeShot = nil
        liveBallPoints = []
        rim = nil
        isManualRim = false

        do {
            guard let movie = try await item.loadTransferable(type: VideoTransferable.self) else {
                errorMessage = "선택한 영상을 불러오지 못했습니다."
                isLoading = false
                return
            }
            let info = try await VideoAssetLoader.load(url: movie.url)
            let playerItem = AVPlayerItem(url: movie.url)
            let avPlayer = AVPlayer(playerItem: playerItem)
            avPlayer.actionAtItemEnd = .pause

            engine.attach(to: playerItem, orientation: info.imageOrientation)
            _ = engine.selectModelVariant(modelVariant)

            self.video = info
            self.player = avPlayer
            self.isLoading = false

            startPlayback()
        } catch {
            errorMessage = error.localizedDescription
            isLoading = false
        }
    }

    // MARK: - 재생 제어

    func togglePlayPause() {
        guard let player else { return }
        if isPlaying {
            player.pause()
            engine.stopStreaming()
            isPlaying = false
        } else {
            // 끝까지 재생된 상태라면 처음부터 다시 시작
            if let duration = player.currentItem?.duration.seconds,
               duration.isFinite, duration > 0,
               player.currentTime().seconds >= duration - 0.1 {
                replayFromStart()
            } else {
                startPlayback()
            }
        }
    }

    func replayFromStart() {
        guard let player else { return }
        player.pause()
        engine.stopStreaming()

        shots = []
        activeShot = nil
        liveBallPoints = []
        if !isManualRim { rim = nil }
        engine.resetForReplay(keepManualRim: isManualRim)
        if isManualRim { engine.setManualRim(rim) }

        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                self?.startPlayback()
            }
        }
    }

    func stopAll() {
        player?.pause()
        engine.stopStreaming()
        isPlaying = false
    }

    private func startPlayback() {
        guard let player else { return }
        engine.startStreaming()
        player.play()
        isPlaying = true
    }

    // MARK: - 모델 전환 (640px ↔ 960px 실시간)

    func setModelVariant(_ variant: Arc45ModelVariant) {
        modelVariant = variant
        if !engine.selectModelVariant(variant) {
            errorMessage = "\(variant.shortLabel) 모델을 번들에서 찾을 수 없습니다."
        } else {
            errorMessage = nil
        }
    }

    // MARK: - 림 수동 보정

    func enableManualRimIfNeeded() {
        isManualRim = true
        if rim == nil {
            rim = RimCalibration(center: NormalizedPoint(x: 0.75, y: 0.58), widthFraction: 0.06)
        }
        engine.setManualRim(rim)
    }

    func syncManualRim(_ updated: RimCalibration?) {
        guard isManualRim else { return }
        engine.setManualRim(updated)
    }

    func clearManualRim() {
        isManualRim = false
        rim = nil
        engine.setManualRim(nil)
    }

    // MARK: - 누적 로그 슛 선택 시점 이동

    func focusShot(at index: Int) {
        guard shots.indices.contains(index) else { return }
        let shot = shots[index]
        player?.pause()
        engine.stopStreaming()
        isPlaying = false
        liveBallPoints = []
        activeShot = shot

        if let timestamp = shot.videoTimestampSeconds {
            let target = CMTime(seconds: max(timestamp - 0.15, 0), preferredTimescale: 600)
            player?.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }
}
