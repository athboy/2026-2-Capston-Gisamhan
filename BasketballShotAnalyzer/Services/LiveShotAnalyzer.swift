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

    private struct PendingShot {
        let track: [TrackedBallPoint]
        let preRimPoints: [TimedBallPoint]
        let rim: RimCalibration
        let heightToWidthRatio: CGFloat
        let measuredAngle: Double
        let fit: TimedTrajectoryFit
        let anchorTime: Double
        let readyAtTime: Double
    }

    private let detector = Arc45ObjectDetector(initialVariant: .fast640)
    private let goalMLClassifier = RimGoalClassifierService()
    private let minimumShotIntervalOverride: Double?
    private var tracker: BallKalmanTracker?
    private var netMotion = NetMotionAnalyzer()
    private var pendingShot: PendingShot?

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
        pendingShot = nil
        netMotion.reset()
        goalMLClassifier.resetBuffer()
        if trailVisible {
            trailVisible = false
            onBall?([])
        }
    }

    /// 영상 종료 시 `+1.00초` 수집 대기 중인 마지막 슛을 즉시 확정한다.
    func flushPendingShot() {
        guard let pending = pendingShot else { return }
        pendingShot = nil
        finalizePendingShot(pending, now: pending.readyAtTime)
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
        goalMLClassifier.recordFrame(
            time: time,
            pixelBuffer: pixelBuffer,
            rim: rim,
            heightToWidthRatio: ratio,
            orientation: orientation
        )

        // 2차 AI 모델의 +1.00초 시공간 창이 모두 모였으면 대기 중인 슛을 즉시 확정한다.
        if let pending = pendingShot {
            if time >= pending.readyAtTime {
                pendingShot = nil
                finalizePendingShot(pending, now: time)
            } else {
                // 직전 슛의 그물 정착(+1.00초) 수집 중에는 리바운드 공으로 중복 트랙을 쌓지 않는다.
                return
            }
        }

        // 3) 중력 기반 Kalman 추적기 갱신
        if tracker == nil {
            tracker = BallKalmanTracker(rim: rim, heightToWidthRatio: ratio)
        }

        let previousCount = tracker?.history.count ?? 0
        let updated = tracker?.update(frameIndex: frameCount, time: time, detections: detections.balls)

        if updated != nil {
            lastBallTime = time
            let history = tracker?.history ?? []

            // 쿨다운 중이거나 2차 AI 창 대기 중 또는 바닥 드리블/굴러감 노이즈는 실시간 궤적 선으로 그리지 않는다.
            if pendingShot == nil,
               time - lastShotTime > effectiveCooldown {
                let activeSegment = Self.extractLatestShotSegment(
                    from: history,
                    rim: rim,
                    heightToWidthRatio: ratio
                )
                if isLikelyAirborneShot(history: activeSegment, rim: rim, heightToWidthRatio: ratio) {
                    trailVisible = true
                    onBall?(activeSegment.map(\.point))
                }
            }

            // 공이 그물 하단까지 통과한 즉시 슛을 확정해 바닥 바운스 유입을 방지하고 즉각 피드백을 띄운다.
            if shouldFinalizeEarly(history: history, rim: rim, heightToWidthRatio: ratio, now: time) {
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

    /// 연속 추적 이력(리바운드 → 패스/드리블 → 캐치/딥 → 슈팅)에서 마지막 슈팅 시도의 릴리즈~림 통과 구간만 분리한다.
    static func extractLatestShotSegment(
        from track: [TrackedBallPoint],
        rim: RimCalibration,
        heightToWidthRatio: CGFloat
    ) -> [TrackedBallPoint] {
        let measuredIndices = track.indices.filter { track[$0].isMeasured }
        guard measuredIndices.count >= 5, let lastTime = track.last?.time else { return track }
        let rwY = rim.widthFraction / max(heightToWidthRatio, 0.1)

        // 1) 최근 2.40초 창 안에서 림 높이 이상으로 솟은 마지막 슈팅 정점(Apex)을 찾는다.
        //    (림에 맞고 높게 튀어 체공 시간이 길어진 노골에서도 에너지 보존상 더 높은 본 슛 정점을 유지한다.)
        let recentAboveRim = measuredIndices.enumerated().filter { _, idx in
            let pt = track[idx]
            return pt.time >= lastTime - 2.40 && pt.point.y >= rim.center.y
        }
        let peakMeasuredPos: Int
        if let bestRecent = recentAboveRim.max(by: { track[$0.element].point.y < track[$1.element].point.y }) {
            peakMeasuredPos = bestRecent.offset
        } else if let bestOverall = measuredIndices.enumerated().max(by: { track[$0.element].point.y < track[$1.element].point.y }) {
            peakMeasuredPos = bestOverall.offset
        } else {
            return track
        }

        let peakIdx = measuredIndices[peakMeasuredPos]
        let peakPt = track[peakIdx]

        // 2) 정점 이전 8프레임 창에서 림으로부터 가장 멀었던 점을 기준으로 수평 접근 부호를 결정한다.
        let lookbackStart = max(0, peakMeasuredPos - 8)
        let preApexSlice = measuredIndices[lookbackStart...peakMeasuredPos]
        let mostDistantPreIdx = preApexSlice.max(by: {
            abs(track[$0].point.x - rim.center.x) < abs(track[$1].point.x - rim.center.x)
        }) ?? peakIdx
        let dxToRim = rim.center.x - track[mostDistantPreIdx].point.x
        let toRimSign: CGFloat = abs(dxToRim) > 0.01
            ? (dxToRim > 0 ? 1.0 : -1.0)
            : ((rim.center.x - peakPt.point.x) >= 0 ? 1.0 : -1.0)

        // 3) 정점에서 과거로 역추적해 패스 역방향 이동·딥(로컬 최저점)·손 안 정지 구간을 잘라낸다.
        //    림 높이 위 상공에서는 천장 조명 1~2프레임 바운딩박스 지터로 상승 아크가 잘리지 않도록 보호한다.
        let handZoneCeilingY = rim.center.y - rwY * 0.15
        var releaseMeasuredPos = peakMeasuredPos
        if peakMeasuredPos > 0 {
            for pos in stride(from: peakMeasuredPos - 1, through: 0, by: -1) {
                let prev = track[measuredIndices[pos]]
                let curr = track[measuredIndices[pos + 1]]

                // 조건 A: 추적 시간 단절 또는 물리적 최대 상승 시간(1.20초) 초과
                if curr.time - prev.time > 0.40 || peakPt.time - prev.time > 1.20 {
                    break
                }

                if curr.point.y > handZoneCeilingY {
                    // 상공 비행 구간: 딥/정지 절단 금지, 4프레임 누적 뚜렷한 역행(>0.025)만 차단
                    let aheadHigh = track[measuredIndices[min(pos + 4, peakMeasuredPos)]]
                    if (aheadHigh.point.x - prev.point.x) * toRimSign < -0.025 {
                        break
                    }
                } else {
                    // 슈터 손·패스·드리블 높이 구간: 3프레임 창으로 패스 역행·딥 최저점·손 정지 정밀 절단
                    let aheadLow = track[measuredIndices[min(pos + 3, peakMeasuredPos)]]
                    let dxForward = aheadLow.point.x - prev.point.x
                    let dyForward = aheadLow.point.y - prev.point.y
                    let dtWindow = max(aheadLow.time - prev.time, 1e-3)
                    let vyForward = Double(dyForward) / dtWindow
                    let speedForward = hypot(Double(dxForward), Double(dyForward)) / dtWindow

                    if dxForward * toRimSign < -0.010 {
                        break
                    }
                    if dyForward < -0.010 {
                        break
                    }
                    if vyForward < 0.04 && speedForward < 0.12 {
                        break
                    }
                }

                releaseMeasuredPos = pos
            }
        }

        let releaseTrackIndex = measuredIndices[releaseMeasuredPos]
        return Array(track[releaseTrackIndex...])
    }

    /// 바닥에서 굴러가는 공이 아닌 공중 슈팅 궤적 후보인지 판별한다.
    private func isLikelyAirborneShot(
        history: [TrackedBallPoint],
        rim: RimCalibration,
        heightToWidthRatio: CGFloat
    ) -> Bool {
        guard history.count >= 2 else { return false }
        let rwY = rim.widthFraction / max(heightToWidthRatio, 0.1)
        let elevatedY = rim.center.y - rwY * 1.15
        return history.contains { $0.point.y >= elevatedY || $0.vy > 0.08 }
    }

    /// 그물 하단 통과 또는 림/백보드 충돌 후 외곽 이탈 시 조기 확정 여부를 판별한다.
    static func shouldFinalizeEarlyTrack(
        history: [TrackedBallPoint],
        rim: RimCalibration,
        heightToWidthRatio: CGFloat
    ) -> Bool {
        let segment = extractLatestShotSegment(
            from: history,
            rim: rim,
            heightToWidthRatio: heightToWidthRatio
        )
        let measured = segment.filter(\.isMeasured)
        guard measured.count >= 5,
              let firstMeasured = measured.first,
              let last = segment.last else { return false }
        guard abs(firstMeasured.point.x - rim.center.x) >= Tuning.shotMinStart * 0.70 else { return false }

        let rwX = rim.widthFraction
        let rwY = rim.widthFraction / max(heightToWidthRatio, 0.1)
        guard let peakIdx = segment.indices.max(by: { segment[$0].point.y < segment[$1].point.y }),
              segment[peakIdx].point.y >= rim.center.y,
              last.time > segment[peakIdx].time + 0.06 else { return false }

        // 경로 1·2: 림 수평 근접 이후 그물 하단 아래로 빠져나간 경우 (스위시·골·수직 낙하 에어볼)
        let approachedRimHorizontally = segment[peakIdx...].contains {
            abs($0.point.x - rim.center.x) <= max(rwX * 2.8, 0.08)
        }
        let clearedNetMeasured = approachedRimHorizontally && last.isMeasured && last.point.y < rim.center.y - rwY * 1.15
        let droppedFarBelow = approachedRimHorizontally && last.point.y < rim.center.y - rwY * 2.00

        // 경로 3: 림·백보드 충돌 후 외곽(2.6×림폭 이상)으로 멀어지며 튀어나간 노골
        // (림 위에서 살짝 튀었다 들어가는 Rim-Bounce-In은 1.5×림폭 안에서 움직이므로 조기 절단되지 않는다.)
        let firstRimZoneIdx = segment[peakIdx...].firstIndex(where: {
            abs($0.point.x - rim.center.x) <= max(rwX * 2.4, 0.075)
                && $0.point.y <= rim.center.y + rwY * 0.95
        })
        var bouncedOutFromRim = false
        if let arrivalIdx = firstRimZoneIdx,
           last.isMeasured,
           last.time >= segment[arrivalIdx].time + 0.18 {
            let lastDistX = abs(last.point.x - rim.center.x)
            let minPostPeakDistX = segment[peakIdx...].map { abs($0.point.x - rim.center.x) }.min() ?? lastDistX
            bouncedOutFromRim = lastDistX >= max(rwX * 2.6, 0.085)
                && lastDistX >= minPostPeakDistX + max(rwX * 1.1, 0.035)
        }

        return clearedNetMeasured || droppedFarBelow || bouncedOutFromRim
    }

    private func shouldFinalizeEarly(
        history: [TrackedBallPoint],
        rim: RimCalibration,
        heightToWidthRatio: CGFloat,
        now: Double
    ) -> Bool {
        guard now - lastShotTime > effectiveCooldown else { return false }
        return Self.shouldFinalizeEarlyTrack(
            history: history,
            rim: rim,
            heightToWidthRatio: heightToWidthRatio
        )
    }

    /// 공중 비행 도중 끊긴 미완성 조각이나 리바운드 공을 걸러내고, 실제로 림 근처까지 날아와 하강한 슛만 통과시킨다.
    /// - Note: 옵션 1(균형형) 기준 — 림 중심 가로 `2.6 × rimWidth` 이내 도달 + 정점 이후 림 높이 부근 하강 필수.
    static func isCompleteShotAttempt(
        measured: [TrackedBallPoint],
        fit: TimedTrajectoryFit,
        rim: RimCalibration,
        heightToWidthRatio: CGFloat
    ) -> Bool {
        isCompleteShotAttempt(
            track: measured,
            measured: measured,
            fit: fit,
            rim: rim,
            heightToWidthRatio: heightToWidthRatio
        )
    }

    static func isCompleteShotAttempt(
        track: [TrackedBallPoint],
        measured: [TrackedBallPoint],
        fit: TimedTrajectoryFit,
        rim: RimCalibration,
        heightToWidthRatio: CGFloat
    ) -> Bool {
        guard measured.count >= 5,
              let first = measured.first,
              let last = measured.last else { return false }

        // 1) 최소 이동 거리 및 림으로부터의 최소 출발 거리
        let directSpan = hypot(last.point.x - first.point.x, last.point.y - first.point.y)
        let initialDistX = abs(first.point.x - rim.center.x)
        let minMeasuredDistX = measured.map { abs($0.point.x - rim.center.x) }.min() ?? .greatestFiniteMagnitude
        let minTrackDistX = track.map { abs($0.point.x - rim.center.x) }.min() ?? minMeasuredDistX
        let effectiveSpan = max(directSpan, initialDistX - minMeasuredDistX)
        guard effectiveSpan >= Tuning.ballMinSpan * 0.85,
              initialDistX >= Tuning.shotMinStart * 0.70 else { return false }

        // 2) 림을 향해 다가가는 방향인지 확인 (리바운드·아웃렛 패스 차단, 앞림 맞고 슈터 쪽으로 강하게 반발한 노골은 허용)
        let closestPt = measured.min(by: { abs($0.point.x - rim.center.x) < abs($1.point.x - rim.center.x) }) ?? last
        let approachDx = closestPt.point.x - first.point.x
        let toRimX = rim.center.x - first.point.x
        guard abs(approachDx) > 0.02,
              approachDx * toRimX > 0,
              initialDistX - minMeasuredDistX >= 0.04 else { return false }

        // 3) 림 수평 근접 도달 및 포물선 지향점 검사 (뱅크샷·짧은/긴 에어볼 포함)
        let maxArrivalDx = max(rim.widthFraction * 2.6, 0.075)
        let maxMeasuredArrivalDx = max(rim.widthFraction * 3.2, 0.095)
        let maxCrossingErrorX = max(rim.widthFraction * 3.5, 0.11)
        guard minTrackDistX <= maxArrivalDx,
              minMeasuredDistX <= maxMeasuredArrivalDx,
              abs(fit.crossingX - rim.center.x) <= maxCrossingErrorX else { return false }

        // 4) 포물선 정점이 림보다 높고 잔차가 허용치 이내이며, 정점 이후 실제로 림·백보드 높이까지 도달했는지 확인
        let apexY = fit.c - (fit.b * fit.b) / (4 * fit.a)
        let allowedRMS = max(Double(Tuning.ballFitError) * 2.5, 0.050)
        guard apexY >= rim.center.y,
              fit.spatialRMSNormalized <= allowedRMS else { return false }

        guard let peakMeasuredIdx = measured.indices.max(by: { measured[$0].point.y < measured[$1].point.y }),
              measured[peakMeasuredIdx].point.y >= rim.center.y else { return false }
        guard let peakTrackIdx = track.indices.max(by: { track[$0].point.y < track[$1].point.y }) else { return false }

        let rwY = rim.widthFraction / max(heightToWidthRatio, 0.1)
        let toRimSign: CGFloat = toRimX >= 0 ? 1.0 : -1.0
        // 공 반지름(~0.48×rwY)을 고려해 림 상단 충돌까지 직접 도달로 인정한다.
        let rimArrivalCeilingY = rim.center.y + rwY * 0.65
        let reachedRimElevation = track[peakTrackIdx...].contains { pt in
            pt.point.y <= rimArrivalCeilingY && abs(pt.point.x - rim.center.x) <= maxArrivalDx
        }
        // 백보드 스퀘어/상단 충돌 후 반발 이탈한 노골도 허용한다 (충돌 없이 상공에서 끊긴 조각은 계속 차단).
        var reboundedFromUpperRimOrBoard = false
        if let impactIdx = track[peakTrackIdx...].firstIndex(where: {
            $0.point.y <= rim.center.y + rwY * 1.00 && abs($0.point.x - rim.center.x) <= maxArrivalDx
        }), impactIdx < track.endIndex - 1 {
            let impactPt = track[impactIdx]
            reboundedFromUpperRimOrBoard = track[(impactIdx + 1)...].contains { pt in
                pt.point.y > impactPt.point.y + 0.004
                    || (pt.point.x - impactPt.point.x) * toRimSign < -0.005
                    || pt.point.y <= rim.center.y + rwY * 0.55
            }
        }
        // 허공 상공에서 끊긴 트랙이 예측점만으로 통과하지 않도록 실측 하강 근접 증거를 함께 요구한다.
        let measuredReachedNearRim = measured[peakMeasuredIdx...].contains { pt in
            pt.point.y <= rim.center.y + rwY * 1.15 && abs(pt.point.x - rim.center.x) <= maxMeasuredArrivalDx
        }
        return (reachedRimElevation || reboundedFromUpperRimOrBoard) && measuredReachedNearRim
    }

    private func evaluateAndEmitShot(
        track: [TrackedBallPoint],
        rim: RimCalibration,
        heightToWidthRatio: CGFloat,
        now: Double
    ) {
        guard pendingShot == nil, now - lastShotTime > effectiveCooldown else { return }

        // 0) 연속 추적 이력(리바운드·패스·드리블)에서 마지막 슈팅 릴리즈~림 통과 구간만 분리
        let shotTrack = Self.extractLatestShotSegment(
            from: track,
            rim: rim,
            heightToWidthRatio: heightToWidthRatio
        )
        let measured = shotTrack.filter(\.isMeasured)
        guard measured.count >= 5,
              let last = measured.last else { return }

        // 1) 첫 림 도달 이전까지의 순수 비행 구간으로 포물선 + 중력가속도 역산 (림 바운스 오염 방지)
        let preRimPoints = Self.incomingFlightPoints(
            from: measured,
            rim: rim,
            heightToWidthRatio: heightToWidthRatio
        )
        guard preRimPoints.count >= 4,
              let fit = ShotPhysics.fitTimedTrajectory(
                points: preRimPoints,
                rim: rim,
                heightToWidthRatio: heightToWidthRatio
              ) else { return }

        // 2) 공중 미완성 조각·리바운드 차단 및 림 도달·하강 완료 검증
        guard Self.isCompleteShotAttempt(
            track: shotTrack,
            measured: measured,
            fit: fit,
            rim: rim,
            heightToWidthRatio: heightToWidthRatio
        ) else { return }

        // 3) 최종 입사각 (4단계 보정 적용 시 CameraCalibration 우선 사용)
        let measuredAngle: Double
        if let calibration = currentCalibration,
           let calibratedAngle = calibration.entryAngle(a: fit.a, b: fit.b, atX: fit.crossingX) {
            measuredAngle = calibratedAngle
        } else {
            measuredAngle = fit.entryAngleDegrees
        }

        // Python extract_candidates.py(find_shot_anchors)와 동일한 픽셀 정사각형 ±1.4*rw 기준 anchorTime 산출
        // (외곽 앞림·백보드 충돌 노골은 림 중심에 가장 근접한 충돌 시점으로 정렬한다.)
        let rwX = rim.widthFraction
        let rwY = rim.widthFraction / max(heightToWidthRatio, 0.1)
        let anchorTime = shotTrack.first(where: {
            abs($0.point.x - rim.center.x) <= rwX * 1.4
                && abs($0.point.y - rim.center.y) <= rwY * 1.4
        })?.time ?? shotTrack.min(by: {
            hypot(($0.point.x - rim.center.x) / max(rwX, 1e-3), ($0.point.y - rim.center.y) / max(rwY, 1e-3))
                < hypot(($1.point.x - rim.center.x) / max(rwX, 1e-3), ($1.point.y - rim.center.y) / max(rwY, 1e-3))
        })?.time ?? last.time

        // 대기열 진입 즉시 쿨다운을 잠가 동일 슛의 후속 조각 중복 카운트를 방지한다.
        lastShotTime = max(now, anchorTime)

        // 실시간 비행 선을 지우고 확정 대기/표시 상태로 전환한다.
        trailVisible = false
        onBall?([])

        let pending = PendingShot(
            track: shotTrack,
            preRimPoints: preRimPoints,
            rim: rim,
            heightToWidthRatio: heightToWidthRatio,
            measuredAngle: measuredAngle,
            fit: fit,
            anchorTime: anchorTime,
            readyAtTime: anchorTime + 1.00
        )

        // 2차 AI 모델이 활성화된 경우 +1.00초 프레임까지 수집한 뒤 추론한다 (학습 16프레임 창과 1:1 일치).
        if goalMLClassifier.isAvailable, now < pending.readyAtTime {
            pendingShot = pending
        } else {
            finalizePendingShot(pending, now: now)
        }
    }

    private func finalizePendingShot(_ pending: PendingShot, now: Double) {
        let track = pending.track
        let rim = pending.rim
        let fit = pending.fit
        let measured = track.filter(\.isMeasured)
        guard let first = measured.first else { return }

        // 5) 물리 신뢰도(중력가속도 역산) 텔레메트리 기록
        if let sanity = fit.sanityCheck {
            lastGravityErrorPercent = sanity.gravityErrorPercent
            lastGravityValid = sanity.isValid
            emitTelemetry()
        }

        // 6) 하이브리드 골/노골 판정 + 2차 Rim-ROI AI 분류기 융합 (Tuning.aiGoalWeight 반영)
        var goalConfig = HybridGoalConfig()
        goalConfig.innerRimRatio = min(max(Tuning.makeRange, 0.78), 0.96)
        goalConfig.mlFusionWeight = Tuning.aiGoalWeight

        let firstApproach = HybridGoalClassifier.firstRimApproachFrame(in: track, rim: rim)
        let preliminary = HybridGoalClassifier.classify(
            track: track,
            rim: rim,
            netMotionRatio: nil,
            config: goalConfig,
            heightToWidthRatio: pending.heightToWidthRatio
        )
        let netRatio = preliminary.crossingFrame.flatMap {
            netMotion.motionRatioAround(crossingFrame: $0, baselineBeforeFrame: firstApproach)
        }
        let mlMadeProb = goalMLClassifier.predictMadeProbability(anchorTime: pending.anchorTime)

        let decision = HybridGoalClassifier.classify(
            track: track,
            rim: rim,
            netMotionRatio: netRatio,
            mlMadeProbability: mlMadeProb,
            config: goalConfig,
            heightToWidthRatio: pending.heightToWidthRatio
        )

        let target = ShotTarget.angle
        let difference = pending.measuredAngle - target
        let feedback: FeedbackTone
        if abs(difference) <= ShotTarget.tolerance { feedback = .perfect }
        else if difference < 0 { feedback = .flat }
        else { feedback = .steep }

        let path = Self.buildDisplayTrajectoryPath(
            shotTrack: track,
            preRimPoints: pending.preRimPoints,
            fit: fit,
            rim: rim,
            made: decision.made
        )

        let avgConfidence = measured.map { Double($0.confidence) }.reduce(0, +) / Double(measured.count)
        lastShotTime = max(lastShotTime, pending.anchorTime + 0.40)

        onShot?(ShotAnalysisReport(
            measuredEntryAngle: pending.measuredAngle,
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
            videoTimestampSeconds: pending.anchorTime + 0.20
        ))
    }

    /// 화면 표시용 최종 궤적을 생성한다.
    /// - 골(`made == true`) 또는 반발 없는 에어볼: 슈터 출발점부터 림 통과 지점까지 매끄러운 회귀 포물선.
    /// - 림/백보드 맞고 튕겨 나간 노골(`!made`): 충돌 지점까지의 매끄러운 포물선 + 충돌 후 꺾여 나가는 실측 반발 꼬리.
    static func buildDisplayTrajectoryPath(
        shotTrack: [TrackedBallPoint],
        preRimPoints: [TimedBallPoint],
        fit: TimedTrajectoryFit,
        rim: RimCalibration,
        made: Bool
    ) -> [NormalizedPoint] {
        let measured = shotTrack.filter(\.isMeasured)
        let startX = measured.first?.point.x ?? preRimPoints.first?.point.x ?? rim.center.x

        if !made,
           let lastPre = preRimPoints.last,
           abs(lastPre.point.x - rim.center.x) <= max(rim.widthFraction * 2.5, 0.08) {
            let rawBounce = measured.filter { $0.time > lastPre.time && $0.time <= lastPre.time + 0.55 }
            if rawBounce.count >= 2 {
                let bouncedUp = rawBounce.contains { $0.point.y > lastPre.point.y + 0.004 }
                let escapedOutX = abs((rawBounce.last?.point.x ?? lastPre.point.x) - rim.center.x)
                    > abs(lastPre.point.x - rim.center.x) + 0.012
                if bouncedUp || escapedOutX {
                    let steps = 36
                    let impactX = lastPre.point.x
                    let parabolaPoints = (0...steps).map { i -> NormalizedPoint in
                        let x = startX + (impactX - startX) * CGFloat(i) / CGFloat(steps)
                        return NormalizedPoint(x: x, y: fit.a * x * x + fit.b * x + fit.c)
                    }
                    let impactVertex = parabolaPoints.last ?? lastPre.point
                    let deltaX = impactVertex.x - lastPre.point.x
                    let deltaY = impactVertex.y - lastPre.point.y
                    var aligned: [NormalizedPoint] = rawBounce.enumerated().map { idx, pt in
                        let decay = max(0.0, 1.0 - CGFloat(idx) / 4.0)
                        return NormalizedPoint(x: pt.point.x + deltaX * decay, y: pt.point.y + deltaY * decay)
                    }
                    if aligned.count >= 3 {
                        var smoothed = aligned
                        for j in 1..<(aligned.count - 1) {
                            smoothed[j] = NormalizedPoint(
                                x: aligned[j - 1].x * 0.25 + aligned[j].x * 0.50 + aligned[j + 1].x * 0.25,
                                y: aligned[j - 1].y * 0.25 + aligned[j].y * 0.50 + aligned[j + 1].y * 0.25
                            )
                        }
                        aligned = smoothed
                    }
                    return parabolaPoints + aligned
                }
            }
        }

        let steps = 40
        let endX = fit.crossingX
        return (0...steps).map { i -> NormalizedPoint in
            let x = startX + (endX - startX) * CGFloat(i) / CGFloat(steps)
            return NormalizedPoint(x: x, y: fit.a * x * x + fit.b * x + fit.c)
        }
    }

    /// 림/백보드 첫 충돌 이전의 순수 포물선 비행 구간만 추출한다 (림 바운스 후 V자 반발 점들이 포물선 회귀를 망치지 않도록 분리).
    static func incomingFlightPoints(
        from measured: [TrackedBallPoint],
        rim: RimCalibration,
        heightToWidthRatio: CGFloat = 9.0 / 16.0
    ) -> [TimedBallPoint] {
        guard !measured.isEmpty else { return [] }
        let rwX = rim.widthFraction
        let rwY = rim.widthFraction / max(heightToWidthRatio, 0.1)
        let toRimSign: CGFloat = (rim.center.x - measured[0].point.x) >= 0 ? 1.0 : -1.0

        var result: [TimedBallPoint] = []
        var maxY: CGFloat = -.greatestFiniteMagnitude
        var passedPeak = false
        var prevAccepted: TrackedBallPoint?

        for pt in measured {
            if !passedPeak {
                if pt.point.y > maxY {
                    maxY = pt.point.y
                } else if result.count >= 2, maxY > rim.center.y, pt.point.y < maxY - 0.01 {
                    passedPeak = true
                }
            }

            // 정점 이후 림·백보드 충돌 권역에서 수직 재상승(림 상단 바운스) 또는 수평 역방향 반발(앞림·백보드 반발)이
            // 감지되면 튀어나간 첫 점을 포함하기 전에 즉시 종료한다.
            if passedPeak, result.count >= 4, let prev = prevAccepted {
                let inCollisionZone = abs(prev.point.x - rim.center.x) <= max(rwX * 2.4, 0.075)
                    && prev.point.y <= rim.center.y + rwY * 1.15
                if inCollisionZone {
                    let bouncedUp = pt.point.y > prev.point.y + 0.003
                    let reboundedAwayX = (pt.point.x - prev.point.x) * toRimSign < -0.004
                    if bouncedUp || reboundedAwayX {
                        break
                    }
                }
            }

            if pt.point.y >= rim.center.y - rwX * 0.20 {
                result.append(pt.timedPoint)
                prevAccepted = pt
            }

            let arrivedAtRimPlane = passedPeak
                && result.count >= 4
                && abs(pt.point.x - rim.center.x) <= max(rwX * 1.6, 0.05)
                && pt.point.y <= rim.center.y + rwY * 0.20
            if arrivedAtRimPlane {
                break
            }
        }

        if result.count >= 4 { return result }
        return measured
            .filter { $0.point.y >= rim.center.y - rwX * 0.20 }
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
