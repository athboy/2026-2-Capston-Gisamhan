import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation

/// YOLO11n Core ML (`ball` + `rim`) + 물리 Kalman 추적기 + 중력 역산 검증 + 하이브리드 골 판정 실시간 파이프라인.
///
/// - 좌표계: Vision 정규화 좌표계(0~1, 좌하단 원점, y 위로 증가)를 일관되게 사용한다.
/// - 모든 프레임 처리는 `LiveCameraService`의 백그라운드 직렬 큐에서 수행된다.
final class LiveShotAnalyzer: @unchecked Sendable {
    var onRim: (@Sendable (RimCalibration) -> Void)?
    var onBall: (@Sendable ([NormalizedPoint]) -> Void)?
    var onShot: (@Sendable (ShotAnalysisReport) -> Void)?
    var onTelemetry: (@Sendable (DetectorTelemetry) -> Void)?

    private let detector = Arc45ObjectDetector(initialVariant: .fast640)
    private var tracker: BallKalmanTracker?
    private var netMotion = NetMotionAnalyzer()

    private let lock = NSLock()
    private var _rim: RimCalibration?
    private var manualRim = false
    private var _calibration: CameraCalibration?

    private var frameCount = 0
    private var lastWidth = 0
    private var lastHeight = 0
    private var lastShotTime = -10.0
    private var lastBallTime = 0.0
    private var trailVisible = false

    // 실시간 FPS 및 Neural Engine 지연시간 계측용 (이동 평균)
    private var smoothedInferenceMs: Double = 0
    private var fpsWindowStartTime: Double = 0
    private var fpsWindowFrames: Int = 0
    private var effectiveFPS: Double = 0
    private var lastGravityErrorPercent: Double?
    private var lastGravityValid: Bool?

    var hasModel: Bool { detector.isLoaded }
    var activeVariant: Arc45ModelVariant { detector.variant }

    init(configuration: TrajectoryDetectionConfiguration = .init()) {
        _ = configuration
    }

    // MARK: - 모델 전환 (640px ↔ 960px)

    @discardableResult
    func selectModelVariant(_ variant: Arc45ModelVariant) -> Bool {
        let switched = detector.selectVariant(variant)
        if switched {
            smoothedInferenceMs = 0
            fpsWindowFrames = 0
            fpsWindowStartTime = 0
            emitTelemetry()
        }
        return switched
    }

    // MARK: - 림 / 보정 상태

    func setManualRim(_ rim: RimCalibration?) {
        lock.lock(); defer { lock.unlock() }
        if let rim {
            _rim = rim
            manualRim = true
        } else {
            manualRim = false
        }
    }

    private var currentRim: RimCalibration? {
        lock.lock(); defer { lock.unlock() }
        return _rim
    }

    func setCalibration(_ calibration: CameraCalibration?) {
        lock.lock(); defer { lock.unlock() }
        _calibration = calibration
    }

    private var currentCalibration: CameraCalibration? {
        lock.lock(); defer { lock.unlock() }
        return _calibration
    }

    /// 화면 방향이 바뀌면 림·보정·추적 상태를 초기화한다.
    func resetForNewOrientation() {
        lock.lock()
        _rim = nil
        manualRim = false
        _calibration = nil
        lock.unlock()
        resetTracking()
    }

    private func resetTracking() {
        tracker?.reset()
        tracker = nil
        netMotion.reset()
        if trailVisible {
            trailVisible = false
            onBall?([])
        }
    }

    // MARK: - 프레임 처리 (카메라 직렬 큐에서 호출)

    func process(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        frameCount += 1
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return }
        let ratio = CGFloat(height) / CGFloat(width)

        if width != lastWidth || height != lastHeight {
            lastWidth = width
            lastHeight = height
            resetTracking()
            return
        }

        guard let detections = detector.detect(in: sampleBuffer) else {
            if frameCount % 30 == 1 { emitTelemetry() }
            return
        }

        updatePerformanceMetrics(inferenceMs: detections.inferenceMs, now: time)

        // 1) 자동 림 탐지 (수동 고정 중이 아닐 때 EMA 스무딩)
        if let foundRim = detections.bestRim {
            updateAutoRim(foundRim)
        }

        guard let rim = currentRim else {
            // 림 확정 전에도 공 검출 위치는 점으로 표시해 실기기 테스트 피드백 제공
            if let bestBall = detections.balls.max(by: { $0.confidence < $1.confidence }) {
                trailVisible = true
                lastBallTime = time
                onBall?([bestBall.center])
            } else if trailVisible, time - lastBallTime > 0.35 {
                trailVisible = false
                onBall?([])
            }
            return
        }

        // 2) 림 하단 그물 ROI 프레임 차분 에너지 갱신
        netMotion.update(frameIndex: frameCount, pixelBuffer: pixelBuffer, rim: rim)

        // 3) 중력 기반 Kalman 추적기 갱신
        if tracker == nil {
            tracker = BallKalmanTracker(rim: rim, heightToWidthRatio: ratio)
        }

        let previousCount = tracker?.history.count ?? 0
        let updated = tracker?.update(frameIndex: frameCount, time: time, detections: detections.balls)

        if let updated {
            lastBallTime = time
            if let history = tracker?.history, history.count >= 2 {
                trailVisible = true
                onBall?(history.map(\.point))
            }

            // 공이 림 아래로 충분히 내려간 경우, 추적 끊김을 기다리지 않고 즉시 슛 확정
            if shouldFinalizeEarly(history: tracker?.history ?? [], rim: rim, now: time) {
                let finishedTrack = tracker?.history ?? []
                tracker?.reset()
                evaluateAndEmitShot(track: finishedTrack, rim: rim, heightToWidthRatio: ratio, now: time)
            }
            _ = updated
        } else {
            // 추적 종료(4프레임 이상 누락): 누적 궤적이 충분하면 슛 평가
            if previousCount >= 5, let finishedTrack = tracker?.history {
                evaluateAndEmitShot(track: finishedTrack, rim: rim, heightToWidthRatio: ratio, now: time)
            }
            tracker?.reset()

            if trailVisible, time - lastBallTime > 0.5 {
                trailVisible = false
                onBall?([])
            }
        }
    }

    // MARK: - 림 자동 스무딩

    private func updateAutoRim(_ found: RimCalibration) {
        lock.lock()
        let manual = manualRim
        let old = _rim
        lock.unlock()
        guard !manual else { return }

        let smoothed: RimCalibration
        if let old {
            let k: CGFloat = 0.3
            smoothed = RimCalibration(
                center: NormalizedPoint(
                    x: old.center.x * (1 - k) + found.center.x * k,
                    y: old.center.y * (1 - k) + found.center.y * k
                ),
                widthFraction: old.widthFraction * (1 - k) + found.widthFraction * k
            )
        } else {
            smoothed = found
        }
        lock.lock(); _rim = smoothed; lock.unlock()
        onRim?(smoothed)
    }

    // MARK: - 슛 확정 & 물리·골 판정

    private func shouldFinalizeEarly(history: [TrackedBallPoint], rim: RimCalibration, now: Double) -> Bool {
        guard history.count >= 8, now - lastShotTime > Tuning.shotCooldown else { return false }
        guard let last = history.last else { return false }
        let crossedRimHeight = history.contains { $0.point.y >= rim.center.y }
        let wellBelowRim = last.point.y < rim.center.y - rim.widthFraction * 1.1
        return crossedRimHeight && wellBelowRim
    }

    private func evaluateAndEmitShot(
        track: [TrackedBallPoint],
        rim: RimCalibration,
        heightToWidthRatio: CGFloat,
        now: Double
    ) {
        guard now - lastShotTime > Tuning.shotCooldown else { return }

        let measured = track.filter(\.isMeasured)
        guard measured.count >= 5,
              let first = measured.first,
              let last = measured.last else { return }

        // 1) 최소 이동 거리 및 림으로부터의 최소 출발 거리 검사 (림 근처 튕김 제거)
        let span = hypot(last.point.x - first.point.x, last.point.y - first.point.y)
        guard span >= Tuning.ballMinSpan,
              abs(first.point.x - rim.center.x) >= Tuning.shotMinStart else { return }

        // 2) 림 높이 진입 이전까지의 실측 포인트로 포물선 + 중력가속도 역산
        let preRimPoints = measured
            .filter { $0.point.y >= rim.center.y - rim.widthFraction * 0.2 }
            .map(\.timedPoint)
        guard preRimPoints.count >= 4,
              let fit = ShotPhysics.fitTimedTrajectory(
                points: preRimPoints,
                rim: rim,
                heightToWidthRatio: heightToWidthRatio
              ) else { return }

        // 3) 포물선 정점이 림보다 높고 잔차가 허용치 이내인지 확인
        let apexY = fit.c - (fit.b * fit.b) / (4 * fit.a)
        guard apexY >= rim.center.y,
              fit.spatialRMSNormalized <= Double(Tuning.ballFitError) * 1.5 else { return }

        // 4) 최종 입사각 (4단계 보정 적용 시 CameraCalibration 우선 사용)
        let measuredAngle: Double
        if let calibration = currentCalibration,
           let calibratedAngle = calibration.entryAngle(a: fit.a, b: fit.b, atX: fit.crossingX) {
            measuredAngle = calibratedAngle
        } else {
            measuredAngle = fit.entryAngleDegrees
        }

        // 5) 물리 신뢰도(중력가속도 역산) 텔레메트리 기록
        if let sanity = fit.sanityCheck {
            lastGravityErrorPercent = sanity.gravityErrorPercent
            lastGravityValid = sanity.isValid
            emitTelemetry()
        }

        // 6) 하이브리드 골/노골 판정 (림 통과 + 원근 크기 비율 + 그물 감속 + 림 하단 ROI 그물 흔들림)
        var goalConfig = HybridGoalConfig()
        goalConfig.innerRimRatio = min(Tuning.makeRange, 0.90)
        let preliminary = HybridGoalClassifier.classify(
            track: track,
            rim: rim,
            netMotionRatio: nil,
            config: goalConfig
        )
        let netRatio = preliminary.crossingFrame.flatMap { netMotion.motionRatioAround(crossingFrame: $0) }
        let decision = HybridGoalClassifier.classify(
            track: track,
            rim: rim,
            netMotionRatio: netRatio,
            config: goalConfig
        )

        let target = ShotTarget.angle
        let difference = measuredAngle - target
        let feedback: FeedbackTone
        if abs(difference) <= ShotTarget.tolerance { feedback = .perfect }
        else if difference < 0 { feedback = .flat }
        else { feedback = .steep }

        let steps = 40
        let startX = first.point.x
        let endX = fit.crossingX
        let path = (0...steps).map { i -> NormalizedPoint in
            let x = startX + (endX - startX) * CGFloat(i) / CGFloat(steps)
            return NormalizedPoint(x: x, y: fit.a * x * x + fit.b * x + fit.c)
        }

        let avgConfidence = measured.map { Double($0.confidence) }.reduce(0, +) / Double(measured.count)
        lastShotTime = now

        onShot?(ShotAnalysisReport(
            measuredEntryAngle: measuredAngle,
            targetEntryAngle: target,
            difference: difference,
            feedback: feedback,
            path: TrajectoryPath(points: path),
            confidence: min(max(avgConfidence, 0), 1),
            physicalEstimate: nil,
            dynamicTargetAvailable: false,
            made: decision.made
        ))
    }

    // MARK: - 실시간 FPS / 추론 지연시간 계측

    private func updatePerformanceMetrics(inferenceMs: Double, now: Double) {
        if smoothedInferenceMs == 0 {
            smoothedInferenceMs = inferenceMs
        } else {
            smoothedInferenceMs = smoothedInferenceMs * 0.85 + inferenceMs * 0.15
        }

        if fpsWindowStartTime == 0 {
            fpsWindowStartTime = now
            fpsWindowFrames = 1
        } else {
            fpsWindowFrames += 1
            let elapsed = now - fpsWindowStartTime
            if elapsed >= 0.5 {
                effectiveFPS = Double(fpsWindowFrames) / elapsed
                fpsWindowStartTime = now
                fpsWindowFrames = 0
                emitTelemetry()
            }
        }
    }

    private func emitTelemetry() {
        onTelemetry?(DetectorTelemetry(
            variant: detector.variant,
            inferenceMs: smoothedInferenceMs,
            effectiveFPS: effectiveFPS,
            modelLoaded: detector.isLoaded,
            lastGravityErrorPercent: lastGravityErrorPercent,
            lastGravityValid: lastGravityValid
        ))
    }
}
