import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO

/// YOLO11n Core ML (`ball` + `rim`) + 물리 Kalman 추적기 + 중력 역산 검증 + 하이브리드 골 판정 실시간 파이프라인.
///
/// - 좌표계: Vision 정규화 좌표계(0~1, 좌하단 원점, y 위로 증가)를 일관되게 사용한다.
/// - 실시간 카메라(`CMSampleBuffer`)와 녹화 영상 스트리밍(`CVPixelBuffer`) 모두 동일한 `process(pixelBuffer:time:orientation:)` 경로를 공유한다.
final class LiveShotAnalyzer: @unchecked Sendable {
    var onRim: (@Sendable (RimCalibration) -> Void)?
    var onBall: (@Sendable ([NormalizedPoint]) -> Void)?
    var onShot: (@Sendable (ShotAnalysisReport) -> Void)?
    var onTelemetry: (@Sendable (DetectorTelemetry) -> Void)?

    private let detector = Arc45ObjectDetector(initialVariant: .fast640)
    private let goalMLClassifier = RimGoalClassifierService()
    private let minimumShotIntervalOverride: Double?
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

    private var effectiveCooldown: Double {
        minimumShotIntervalOverride ?? Tuning.shotCooldown
    }

    init(
        configuration: TrajectoryDetectionConfiguration = .init(),
        minimumShotIntervalOverride: Double? = nil
    ) {
        _ = configuration
        self.minimumShotIntervalOverride = minimumShotIntervalOverride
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

    // MARK: - 림 / 보정 / 세션 상태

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

    /// 영상 처음부터 다시 재생하거나 세션을 초기화할 때 호출한다.
    func resetSession(keepManualRim: Bool = true) {
        lock.lock()
        if !keepManualRim || !manualRim {
            _rim = nil
            manualRim = false
        }
        lock.unlock()

        frameCount = 0
        lastWidth = 0
        lastHeight = 0
        lastShotTime = -10.0
        lastBallTime = 0.0
        smoothedInferenceMs = 0
        fpsWindowStartTime = 0
        fpsWindowFrames = 0
        effectiveFPS = 0
        lastGravityErrorPercent = nil
        lastGravityValid = nil
        resetTracking()
        emitTelemetry()
    }

    private func resetTracking() {
        tracker?.reset()
        tracker = nil
        netMotion.reset()
        goalMLClassifier.resetBuffer()
        if trailVisible {
            trailVisible = false
            onBall?([])
        }
    }

    // MARK: - 프레임 처리 (실시간 카메라 & 영상 스트리밍 공용)

    func process(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        guard time.isFinite else { return }
        process(pixelBuffer: pixelBuffer, time: time, orientation: .up)
    }

    func process(
        pixelBuffer: CVPixelBuffer,
        time: Double,
        orientation: CGImagePropertyOrientation = .up
    ) {
        guard time.isFinite else { return }
        frameCount += 1

        // 영상 되감기(처음부터 다시 재생) 감지 시 추적·쿨다운 상태 초기화
        if time < lastBallTime - 0.25 {
            resetTracking()
            lastShotTime = -10.0
            lastBallTime = time
            fpsWindowStartTime = 0
            fpsWindowFrames = 0
        }

        let rawW = CVPixelBufferGetWidth(pixelBuffer)
        let rawH = CVPixelBufferGetHeight(pixelBuffer)
        guard rawW > 0, rawH > 0 else { return }

        let rotated90 = (
            orientation == .left || orientation == .right
            || orientation == .leftMirrored || orientation == .rightMirrored
        )
        let displayW = rotated90 ? rawH : rawW
        let displayH = rotated90 ? rawW : rawH
        let ratio = CGFloat(displayH) / CGFloat(displayW)

        if displayW != lastWidth || displayH != lastHeight {
            lastWidth = displayW
            lastHeight = displayH
            resetTracking()
            return
        }

        guard let detections = detector.detect(in: pixelBuffer, orientation: orientation) else {
            if frameCount % 30 == 1 { emitTelemetry() }
            return
        }

        updatePerformanceMetrics(inferenceMs: detections.inferenceMs, now: time)

        // 1) 자동 림 탐지 (수동 고정 중이 아닐 때 EMA 스무딩)
        if let foundRim = detections.bestRim {
            updateAutoRim(foundRim)
        }

        guard let rim = currentRim else {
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

        // 2) 림 하단 그물 ROI 프레임 차분 에너지 및 2차 AI용 림 패치 링 버퍼 갱신
        netMotion.update(frameIndex: frameCount, pixelBuffer: pixelBuffer, rim: rim, orientation: orientation)
        goalMLClassifier.recordFrame(time: time, pixelBuffer: pixelBuffer, rim: rim, orientation: orientation)

        // 3) 중력 기반 Kalman 추적기 갱신
        if tracker == nil {
            tracker = BallKalmanTracker(rim: rim, heightToWidthRatio: ratio)
        }

        let previousCount = tracker?.history.count ?? 0
        let updated = tracker?.update(frameIndex: frameCount, time: time, detections: detections.balls)

        if updated != nil {
            lastBallTime = time
            let history = tracker?.history ?? []

            // 쿨다운 중이거나 바닥 드리블/굴러감 노이즈는 실시간 궤적 선으로 그리지 않는다.
            if time - lastShotTime > effectiveCooldown,
               isLikelyAirborneShot(history: history, rim: rim) {
                trailVisible = true
                onBall?(history.map(\.point))
            }

            // 공이 그물 하단까지 통과한 즉시 슛을 확정해 바닥 바운스 유입을 방지하고 즉각 피드백을 띄운다.
            if shouldFinalizeEarly(history: history, rim: rim, now: time) {
                tracker?.reset()
                evaluateAndEmitShot(track: history, rim: rim, heightToWidthRatio: ratio, now: time)
            }
        } else {
            if previousCount >= 5, let finishedTrack = tracker?.history {
                evaluateAndEmitShot(track: finishedTrack, rim: rim, heightToWidthRatio: ratio, now: time)
            }
            tracker?.reset()

            if trailVisible, time - lastBallTime > 0.45 {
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

    /// 바닥에서 굴러가는 공이 아닌 공중 슈팅 궤적 후보인지 판별한다.
    private func isLikelyAirborneShot(history: [TrackedBallPoint], rim: RimCalibration) -> Bool {
        guard history.count >= 2 else { return false }
        let elevatedY = rim.center.y - rim.widthFraction * 1.8
        return history.contains { $0.point.y >= elevatedY || $0.vy > 0.08 }
    }

    private func shouldFinalizeEarly(history: [TrackedBallPoint], rim: RimCalibration, now: Double) -> Bool {
        guard history.count >= 8, now - lastShotTime > effectiveCooldown else { return false }
        guard let last = history.last else { return false }
        let crossedRimHeight = history.contains { $0.point.y >= rim.center.y }
        // 실측 공이 그물 하단 아래로 빠져나왔을 때만 조기 확정 (림 위 바운스 중 조기 절단 방지)
        let clearedNetMeasured = last.isMeasured && last.point.y < rim.center.y - rim.widthFraction * 1.35
        let droppedFarBelow = last.point.y < rim.center.y - rim.widthFraction * 1.95
        return crossedRimHeight && (clearedNetMeasured || droppedFarBelow)
    }

    private func evaluateAndEmitShot(
        track: [TrackedBallPoint],
        rim: RimCalibration,
        heightToWidthRatio: CGFloat,
        now: Double
    ) {
        guard now - lastShotTime > effectiveCooldown else { return }

        let measured = track.filter(\.isMeasured)
        guard measured.count >= 5,
              let first = measured.first,
              let last = measured.last else { return }

        // 1) 최소 이동 거리 및 림으로부터의 최소 출발 거리 검사 (림 근처 튕김 제거)
        let span = hypot(last.point.x - first.point.x, last.point.y - first.point.y)
        guard span >= Tuning.ballMinSpan,
              abs(first.point.x - rim.center.x) >= Tuning.shotMinStart * 0.75 else { return }

        // 2) 첫 림 도달 이전까지의 순수 비행 구간으로만 포물선 + 중력가속도 역산 (림 바운스 오염 방지)
        let preRimPoints = incomingFlightPoints(from: measured, rim: rim)
        guard preRimPoints.count >= 4,
              let fit = ShotPhysics.fitTimedTrajectory(
                points: preRimPoints,
                rim: rim,
                heightToWidthRatio: heightToWidthRatio
              ) else { return }

        // 3) 포물선 정점이 림보다 높고 잔차가 허용치 이내인지 확인
        let apexY = fit.c - (fit.b * fit.b) / (4 * fit.a)
        guard apexY >= rim.center.y,
              fit.spatialRMSNormalized <= Double(Tuning.ballFitError) * 1.8 else { return }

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

        // 6) 하이브리드 골/노골 판정 + 선택적 2차 Rim-ROI AI 분류기 융합
        var goalConfig = HybridGoalConfig()
        goalConfig.innerRimRatio = min(max(Tuning.makeRange, 0.78), 0.96)
        let firstApproach = HybridGoalClassifier.firstRimApproachFrame(in: track, rim: rim)
        let preliminary = HybridGoalClassifier.classify(
            track: track,
            rim: rim,
            netMotionRatio: nil,
            config: goalConfig
        )
        let netRatio = preliminary.crossingFrame.flatMap {
            netMotion.motionRatioAround(crossingFrame: $0, baselineBeforeFrame: firstApproach)
        }
        let anchorTime = track.first(where: {
            abs($0.point.x - rim.center.x) <= rim.widthFraction * 1.4
                && abs($0.point.y - rim.center.y) <= rim.widthFraction * 1.4
        })?.time ?? last.time
        let mlMadeProb = goalMLClassifier.predictMadeProbability(anchorTime: anchorTime)

        let decision = HybridGoalClassifier.classify(
            track: track,
            rim: rim,
            netMotionRatio: netRatio,
            mlMadeProbability: mlMadeProb,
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

        // 실시간 비행 선을 지우고 확정 포물선으로 깔끔하게 전환한다.
        trailVisible = false
        onBall?([])

        onShot?(ShotAnalysisReport(
            measuredEntryAngle: measuredAngle,
            targetEntryAngle: target,
            difference: difference,
            feedback: feedback,
            path: TrajectoryPath(points: path),
            confidence: min(max(avgConfidence, 0), 1),
            physicalEstimate: nil,
            dynamicTargetAvailable: false,
            made: decision.made,
            gravityErrorPercent: fit.sanityCheck?.gravityErrorPercent,
            gravityValid: fit.sanityCheck?.isValid,
            goalDecision: decision,
            videoTimestampSeconds: now
        ))
    }

    /// 림/백보드 첫 충돌 이전의 순수 포물선 비행 구간만 추출한다 (림 바운스 후 점들이 포물선 회귀를 망치지 않도록 분리).
    private func incomingFlightPoints(from measured: [TrackedBallPoint], rim: RimCalibration) -> [TimedBallPoint] {
        var result: [TimedBallPoint] = []
        var maxY: CGFloat = -.greatestFiniteMagnitude
        var passedPeak = false

        for pt in measured {
            if pt.point.y > maxY {
                maxY = pt.point.y
            } else if result.count >= 2, maxY > rim.center.y, pt.point.y < maxY - 0.01 {
                passedPeak = true
            }

            if pt.point.y >= rim.center.y - rim.widthFraction * 0.20 {
                result.append(pt.timedPoint)
            }

            let arrivedNearRim = passedPeak
                && result.count >= 4
                && abs(pt.point.x - rim.center.x) <= rim.widthFraction * 1.35
                && pt.point.y <= rim.center.y + rim.widthFraction * 0.20
            if arrivedNearRim {
                break
            }
        }

        if result.count >= 4 { return result }
        return measured
            .filter { $0.point.y >= rim.center.y - rim.widthFraction * 0.20 }
            .map(\.timedPoint)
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
