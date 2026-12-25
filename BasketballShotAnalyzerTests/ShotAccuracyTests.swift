import CoreGraphics
import CoreVideo
import ImageIO
import XCTest
@testable import BasketballShotAnalyzer

final class ShotAccuracyTests: XCTestCase {
    private let aspectRatio: CGFloat = 9.0 / 16.0 // 16:9 가로 영상 (height / width)
    private let rim = RimCalibration(
        center: NormalizedPoint(x: 0.78, y: 0.62),
        widthFraction: 0.06 // 45cm / 0.06 = 7.5 m/normX
    )

    // MARK: - 1. 물리 포물선 및 중력가속도 역산 검증

    func testTimedTrajectoryFitRecovers45DegreeAndGravity() throws {
        let points = makeSyntheticShot(entryAngleDegrees: 45.0, direction: 1.0)
        let fit = try XCTUnwrap(
            ShotPhysics.fitTimedTrajectory(
                points: points,
                rim: rim,
                heightToWidthRatio: aspectRatio
            )
        )

        XCTAssertEqual(fit.entryAngleDegrees, 45.0, accuracy: 0.05)
        let sanity = try XCTUnwrap(fit.sanityCheck)
        XCTAssertEqual(sanity.measuredGravityMetersPerSecondSquared, ShotPhysics.gravity, accuracy: 0.05)
        XCTAssertLessThan(sanity.gravityErrorPercent, 0.5)
        XCTAssertTrue(sanity.isValid)
        XCTAssertLessThan(fit.spatialRMSNormalized, 1e-5)
    }

    func testTimedTrajectoryFitRecovers50DegreeRightToLeft() throws {
        let leftRim = RimCalibration(center: NormalizedPoint(x: 0.22, y: 0.62), widthFraction: 0.06)
        let points = makeSyntheticShot(entryAngleDegrees: 50.0, direction: -1.0, targetRim: leftRim)
        let fit = try XCTUnwrap(
            ShotPhysics.fitTimedTrajectory(
                points: points,
                rim: leftRim,
                heightToWidthRatio: aspectRatio
            )
        )

        XCTAssertEqual(fit.entryAngleDegrees, 50.0, accuracy: 0.05)
        let sanity = try XCTUnwrap(fit.sanityCheck)
        XCTAssertEqual(sanity.measuredGravityMetersPerSecondSquared, ShotPhysics.gravity, accuracy: 0.05)
        XCTAssertTrue(sanity.isValid)
    }

    // MARK: - 2. Kalman 추적기 누락 보간 및 오탐 차단 검증

    func testKalmanTrackerBridgesMissingFramesAndRejectsOutlier() {
        var tracker = BallKalmanTracker(rim: rim, heightToWidthRatio: aspectRatio)
        let fps = 60.0
        let scaleX = Double(rim.metersPerNormalizedX)
        let scaleY = Double(rim.metersPerNormalizedY(heightToWidthRatio: aspectRatio))

        let vxMeters = 4.2
        let vy0Meters = 6.0
        let startX = 0.28
        let startY = 0.35
        let ballWidth: CGFloat = rim.widthFraction * 0.533

        for idx in 0..<20 {
            let t = Double(idx) / fps
            let x = startX + (vxMeters * t) / scaleX
            let y = startY + (vy0Meters * t - 0.5 * ShotPhysics.gravity * t * t) / scaleY

            var detections: [BallDetection] = []
            if idx != 8 && idx != 9 {
                detections.append(
                    BallDetection(
                        center: NormalizedPoint(x: CGFloat(x), y: CGFloat(y)),
                        widthFraction: ballWidth,
                        heightFraction: ballWidth / aspectRatio,
                        confidence: 0.90
                    )
                )
                if idx >= 1 {
                    // 멀리 떨어진 고신뢰도 배경 오탐은 게이팅으로 무시되어야 함
                    detections.append(
                        BallDetection(
                            center: NormalizedPoint(x: 0.05, y: 0.90),
                            widthFraction: ballWidth,
                            heightFraction: ballWidth / aspectRatio,
                            confidence: 0.98
                        )
                    )
                }
            }

            let updated = tracker.update(frameIndex: idx, time: t, detections: detections)
            XCTAssertNotNil(updated)
        }

        XCTAssertEqual(tracker.history.count, 20)
        XCTAssertFalse(tracker.history[8].isMeasured)
        XCTAssertFalse(tracker.history[9].isMeasured)
        XCTAssertTrue(tracker.history[10].isMeasured)
        XCTAssertGreaterThan(tracker.history.last!.point.x, 0.40)
    }

    // MARK: - 3. 측면 시점 하이브리드 골 판정 검증

    func testHybridGoalClassifierSwishMade() {
        let track = makeCrossingTrack(
            ballWidthFraction: rim.widthFraction * 0.533,
            postVxFactor: 0.40,
            bounceUp: false
        )
        let decision = HybridGoalClassifier.classify(track: track, rim: rim, netMotionRatio: 3.1)

        XCTAssertTrue(decision.made)
        XCTAssertTrue(decision.perspectiveSizeOK)
        XCTAssertTrue(decision.netBrakingDetected)
        XCTAssertTrue(decision.netMotionDetected)
    }

    func testHybridGoalClassifierRejectsFrontAirballWithSame2DCrossing() {
        // 2D 좌표는 림 중앙을 지나지만 카메라에 가까워 공이 지나치게 크고(0.85배) 그물 감속·흔들림 없음
        let track = makeCrossingTrack(
            ballWidthFraction: rim.widthFraction * 0.85,
            postVxFactor: 1.0,
            bounceUp: false
        )
        let decision = HybridGoalClassifier.classify(track: track, rim: rim, netMotionRatio: 1.05)

        XCTAssertFalse(decision.made)
        XCTAssertFalse(decision.perspectiveSizeOK)
        XCTAssertFalse(decision.netBrakingDetected)
        XCTAssertFalse(decision.netMotionDetected)
    }

    func testHybridGoalClassifierRejectsRimBounceOut() {
        let track = makeCrossingTrack(
            ballWidthFraction: rim.widthFraction * 0.533,
            postVxFactor: 1.0,
            bounceUp: true
        )
        let decision = HybridGoalClassifier.classify(track: track, rim: rim, netMotionRatio: 2.2)

        XCTAssertFalse(decision.made)
        XCTAssertTrue(decision.bouncedOut)
    }

    // MARK: - 4. Core ML (.mlpackage) 모델 번들 로드 검증

    func testArc45CoreMLModelsLoadAndSwitch() {
        let detector = Arc45ObjectDetector(initialVariant: .fast640)
        XCTAssertTrue(detector.isLoaded, "Arc45Detector640.mlmodelc 로드 실패")
        XCTAssertEqual(detector.variant, .fast640)

        XCTAssertTrue(detector.selectVariant(.accurate960), "Arc45Detector960.mlmodelc 전환 실패")
        XCTAssertEqual(detector.variant, .accurate960)
        XCTAssertTrue(detector.isLoaded)
    }

    // MARK: - 5. 림 상단 평면 보정 · 바닥 바운스 분리 · 회전 그물 모션 검증

    func testRimCalibrationAdjustsTopPlaneForNetInclusiveBox() {
        // 그물 포함 세로 긴 박스 (box.midY = 0.525, box.maxY = 0.57) → 철제 림 상단 평면(> 0.55)으로 보정
        let netBox = CGRect(x: 0.75, y: 0.48, width: 0.05, height: 0.09)
        let netRim = Arc45ObjectDetector.rimCalibration(from: netBox)
        XCTAssertEqual(netRim.center.x, netBox.midX, accuracy: 1e-4)
        XCTAssertGreaterThan(netRim.center.y, 0.55)
        XCTAssertLessThan(netRim.center.y, netBox.maxY)

        // 철제 링만 타이트하게 잡힌 납작한 박스 → midY 유지
        let tightBox = CGRect(x: 0.75, y: 0.55, width: 0.05, height: 0.02)
        let tightRim = Arc45ObjectDetector.rimCalibration(from: tightBox)
        XCTAssertEqual(tightRim.center.y, tightBox.midY, accuracy: 1e-4)
    }

    func testHybridGoalClassifierIgnoresFloorBounceAfterSwish() {
        var track = makeCrossingTrack(
            ballWidthFraction: rim.widthFraction * 0.533,
            postVxFactor: 0.45,
            bounceUp: false
        )

        // 그물을 통과한 뒤 코트 바닥에 떨어져 위로 튀어 오르고 옆으로 굴러가는 15프레임 추가
        let fps = 60.0
        for extra in 0..<15 {
            let frameIdx = track.count
            let t = Double(frameIdx) / fps
            let y: CGFloat = extra < 5
                ? 0.25 - CGFloat(extra) * 0.025
                : 0.15 + CGFloat(extra - 5) * 0.015 // 바닥에서 위로 크게 바운스
            let x: CGFloat = rim.center.x + CGFloat(extra) * 0.018 // 바닥에서 옆으로 굴러감
            track.append(
                TrackedBallPoint(
                    frameIndex: frameIdx,
                    time: t,
                    point: NormalizedPoint(x: x, y: y),
                    vx: 0.9,
                    vy: extra < 5 ? -1.2 : 0.9,
                    widthFraction: rim.widthFraction * 0.533,
                    isMeasured: true,
                    confidence: 0.92
                )
            )
        }

        let decision = HybridGoalClassifier.classify(track: track, rim: rim, netMotionRatio: 2.8)
        XCTAssertTrue(decision.made)
        XCTAssertFalse(decision.bouncedOut)
        XCTAssertTrue(decision.throughNetConfirmed)
    }

    func testNetMotionAnalyzerHandlesLandscapeLeftOrientationAndRimJitter() throws {
        let width = 320
        let height = 180
        var analyzer = NetMotionAnalyzer()
        let baseRim = RimCalibration(center: NormalizedPoint(x: 0.75, y: 0.60), widthFraction: 0.08)

        for f in 0..<22 {
            let jitter: CGFloat = (f % 2 == 0) ? 0.002 : -0.002
            let jitteredRim = RimCalibration(
                center: NormalizedPoint(x: baseRim.center.x + jitter, y: baseRim.center.y - jitter),
                widthFraction: baseRim.widthFraction
            )
            let isSpike = (14...17).contains(f)
            let buffer = try makeTestPixelBuffer(
                width: width,
                height: height,
                rim: baseRim,
                orientation: .down,
                spikeBright: isSpike && (f % 2 == 0),
                spikeDim: isSpike && (f % 2 == 1)
            )
            analyzer.update(frameIndex: f, pixelBuffer: buffer, rim: jitteredRim, orientation: .down)
        }

        let ratio = try XCTUnwrap(analyzer.motionRatioAround(crossingFrame: 14))
        XCTAssertGreaterThan(ratio, 3.0)
    }

    // MARK: - 6. 림 맞고 들어간 골(Rim-Bounce-In) & 백보드 뱅크샷(림 가림) 검증

    func testHybridGoalClassifierRecognizesRimBounceIn() {
        let fps = 60.0
        let bw = rim.widthFraction * 0.533
        var track: [TrackedBallPoint] = []

        // 1차 접근: 왼쪽에서 림 가장자리로 진입 → 림에 맞고 살짝 아래로 스친 뒤 위로 튕겨 오름
        let waypoints: [(CGFloat, CGFloat)] = [
            (rim.center.x - 0.08, rim.center.y + 0.09),
            (rim.center.x - 0.06, rim.center.y + 0.06),
            (rim.center.x - 0.04, rim.center.y + 0.03),
            (rim.center.x - 0.025, rim.center.y + 0.005),
            (rim.center.x - 0.020, rim.center.y - 0.004), // 1차 림 가장자리 접촉
            (rim.center.x - 0.014, rim.center.y + 0.035), // 위로 튕겨 오름
            (rim.center.x - 0.008, rim.center.y + 0.055), // 2차 정점
            (rim.center.x - 0.004, rim.center.y + 0.025), // 다시 하강 시작
            (rim.center.x - 0.002, rim.center.y - 0.015), // 2차 림 중심 통과
            (rim.center.x - 0.001, rim.center.y - 0.045), // 그물 중심 하강
            (rim.center.x, rim.center.y - 0.075),         // 그물 하단 통과
        ]

        for (i, wp) in waypoints.enumerated() {
            track.append(
                TrackedBallPoint(
                    frameIndex: i,
                    time: Double(i) / fps,
                    point: NormalizedPoint(x: wp.0, y: wp.1),
                    vx: 0,
                    vy: 0,
                    widthFraction: bw,
                    isMeasured: true,
                    confidence: 0.90
                )
            )
        }

        let decision = HybridGoalClassifier.classify(track: track, rim: rim, netMotionRatio: 2.6)
        XCTAssertTrue(decision.made)
        XCTAssertFalse(decision.bouncedOut)
        XCTAssertTrue(decision.throughNetConfirmed)
    }

    func testHybridGoalClassifierRecognizesBankShotWithRimOcclusion() {
        // 원거리 코트 림(폭 0.030) + 오른쪽→왼쪽 백보드 뱅크샷 + 6프레임(0.10초) 림/백보드 가림 시뮬레이션
        let farRim = RimCalibration(center: NormalizedPoint(x: 0.24, y: 0.56), widthFraction: 0.030)
        var tracker = BallKalmanTracker(rim: farRim, heightToWidthRatio: aspectRatio)
        let fps = 60.0
        let bw = farRim.widthFraction * 0.55

        // 0..7: 오른쪽에서 백보드 쪽(림 중심보다 살짝 왼쪽)으로 하강 접근
        let prePoints: [(CGFloat, CGFloat)] = [
            (0.36, 0.64), (0.34, 0.635), (0.32, 0.628), (0.30, 0.618),
            (0.28, 0.605), (0.26, 0.592), (0.245, 0.580), (0.232, 0.570),
        ]
        for (i, pt) in prePoints.enumerated() {
            let det = BallDetection(
                center: NormalizedPoint(x: pt.0, y: pt.1),
                widthFraction: bw,
                heightFraction: bw / aspectRatio,
                confidence: 0.91
            )
            XCTAssertNotNil(tracker.update(frameIndex: i, time: Double(i) / fps, detections: [det]))
        }

        // 8..13: 백보드·림·그물 겹침으로 6프레임 탐지 누락 (기존 4프레임 한계로는 여기서 추적이 끊겼음)
        for i in 8...13 {
            XCTAssertNotNil(tracker.update(frameIndex: i, time: Double(i) / fps, detections: []))
        }

        // 14..18: 백보드 맞고 그물 중앙 아래로 수직 낙하하며 재포착
        let postPoints: [(CGFloat, CGFloat)] = [
            (0.238, 0.548), (0.239, 0.534), (0.240, 0.518), (0.241, 0.502), (0.241, 0.486),
        ]
        for (offset, pt) in postPoints.enumerated() {
            let idx = 14 + offset
            let det = BallDetection(
                center: NormalizedPoint(x: pt.0, y: pt.1),
                widthFraction: bw,
                heightFraction: bw / aspectRatio,
                confidence: 0.89
            )
            XCTAssertNotNil(tracker.update(frameIndex: idx, time: Double(idx) / fps, detections: [det]))
        }

        let decision = HybridGoalClassifier.classify(track: tracker.history, rim: farRim, netMotionRatio: 2.5)
        XCTAssertTrue(decision.rimCrossingOK)
        XCTAssertTrue(decision.throughNetConfirmed)
        XCTAssertTrue(decision.made)
    }

    // MARK: - 7. 2차 Rim-ROI 골 분류기 Core ML 로드·추론 및 융합 가중치 검증

    func testRimGoalClassifierLoadsAndPredictsProbability() throws {
        let classifier = RimGoalClassifierService()
        XCTAssertTrue(classifier.isAvailable, "Arc45GoalClassifier.mlmodelc 번들 로드 실패")

        let baseRim = RimCalibration(center: NormalizedPoint(x: 0.75, y: 0.60), widthFraction: 0.08)
        for i in 0..<22 {
            let t = Double(i) / 15.0 // 0.0s ~ 1.4s
            let buffer = try makeTestPixelBuffer(
                width: 320,
                height: 180,
                rim: baseRim,
                orientation: .up,
                spikeBright: (5...10).contains(i),
                spikeDim: false
            )
            classifier.recordFrame(
                time: t,
                pixelBuffer: buffer,
                rim: baseRim,
                heightToWidthRatio: aspectRatio,
                orientation: .up
            )
        }

        let prob = try XCTUnwrap(classifier.predictMadeProbability(anchorTime: 0.25))
        XCTAssertTrue(prob.isFinite)
        XCTAssertGreaterThanOrEqual(prob, 0.0)
        XCTAssertLessThanOrEqual(prob, 1.0)

        // 융합 비중 검증: mlFusionWeight = 0.0(물리 단독) vs 0.70(하이브리드)
        let airballTrack = makeCrossingTrack(
            ballWidthFraction: rim.widthFraction * 0.85,
            postVxFactor: 1.0,
            bounceUp: false
        )
        var physicsOnlyConfig = HybridGoalConfig()
        physicsOnlyConfig.mlFusionWeight = 0.0
        let physicsOnly = HybridGoalClassifier.classify(
            track: airballTrack,
            rim: rim,
            netMotionRatio: 1.05,
            mlMadeProbability: 0.95,
            config: physicsOnlyConfig
        )
        XCTAssertFalse(physicsOnly.made)

        var hybridConfig = HybridGoalConfig()
        hybridConfig.mlFusionWeight = 0.70
        let rescued = HybridGoalClassifier.classify(
            track: airballTrack,
            rim: rim,
            netMotionRatio: 1.05,
            mlMadeProbability: 0.95,
            config: hybridConfig
        )
        XCTAssertTrue(rescued.made)
        XCTAssertTrue(rescued.debugSummary.contains("AI(95%)"))
    }

    // MARK: - 8. 공중 미완성 궤적 조기 종료(중복 판정) 차단 & 짧은 에어볼 허용 검증

    func testIncompleteMidFlightAndReboundTracksAreRejectedWhileShortAirballIsAccepted() throws {
        let farRim = RimCalibration(center: NormalizedPoint(x: 0.24, y: 0.56), widthFraction: 0.032)
        let fullTimed = makeSyntheticShot(entryAngleDegrees: 45.0, direction: -1.0, targetRim: farRim)
        var fullTrack: [TrackedBallPoint] = fullTimed.enumerated().map { idx, tp in
            TrackedBallPoint(
                frameIndex: idx,
                time: tp.time,
                point: tp.point,
                vx: -0.5,
                vy: 0,
                widthFraction: farRim.widthFraction * 0.533,
                isMeasured: true,
                confidence: 0.90
            )
        }
        // 실제 림 높이 통과 완료 지점 추가
        fullTrack.append(
            TrackedBallPoint(
                frameIndex: fullTrack.count,
                time: (fullTrack.last?.time ?? 1.0) + 0.06,
                point: NormalizedPoint(x: farRim.center.x, y: farRim.center.y - 0.01),
                vx: -0.3,
                vy: -0.5,
                widthFraction: farRim.widthFraction * 0.533,
                isMeasured: true,
                confidence: 0.90
            )
        )

        // Case 1: 림에 도달하기 전 허공 중간(전반부 6점)에서 끊긴 미완성 조각 → 절대 슛 확정 불가
        let midFlightHalf = Array(fullTrack.prefix(6))
        let midFit = try XCTUnwrap(
            ShotPhysics.fitTimedTrajectory(
                points: midFlightHalf.map(\.timedPoint),
                rim: farRim,
                heightToWidthRatio: aspectRatio
            )
        )
        XCTAssertFalse(
            LiveShotAnalyzer.isCompleteShotAttempt(
                measured: midFlightHalf,
                fit: midFit,
                rim: farRim,
                heightToWidthRatio: aspectRatio
            )
        )

        // Case 2: 수평으로 가까워졌지만 아직 림보다 훨씬 높은 상공에서 끊긴 조각 → 슛 확정 불가
        let highCutoff = fullTrack.filter { $0.point.y > farRim.center.y + 0.06 }
        if highCutoff.count >= 5,
           let highFit = ShotPhysics.fitTimedTrajectory(
            points: highCutoff.map(\.timedPoint),
            rim: farRim,
            heightToWidthRatio: aspectRatio
           ) {
            XCTAssertFalse(
                LiveShotAnalyzer.isCompleteShotAttempt(
                    measured: highCutoff,
                    fit: highFit,
                    rim: farRim,
                    heightToWidthRatio: aspectRatio
                )
            )
        }

        // Case 3: 림 높이까지 실제로 하강 완료한 정상 슛 → 슛 1개로 정상 인정
        let fullFit = try XCTUnwrap(
            ShotPhysics.fitTimedTrajectory(
                points: fullTrack.map(\.timedPoint),
                rim: farRim,
                heightToWidthRatio: aspectRatio
            )
        )
        XCTAssertTrue(
            LiveShotAnalyzer.isCompleteShotAttempt(
                measured: fullTrack,
                fit: fullFit,
                rim: farRim,
                heightToWidthRatio: aspectRatio
            )
        )

        // Case 4 (옵션 1): 림 앞 2.0×림폭(약 0.9m) 지점까지 날아와 림 높이 아래로 떨어진 짧은 에어볼 → MISS 1개로 인정
        let shortTarget = RimCalibration(
            center: NormalizedPoint(x: farRim.center.x + farRim.widthFraction * 2.0, y: farRim.center.y),
            widthFraction: farRim.widthFraction
        )
        let shortTimed = makeSyntheticShot(entryAngleDegrees: 45.0, direction: -1.0, targetRim: shortTarget)
        var shortTrack: [TrackedBallPoint] = shortTimed.enumerated().map { idx, tp in
            TrackedBallPoint(
                frameIndex: idx,
                time: tp.time,
                point: tp.point,
                vx: -0.45,
                vy: 0,
                widthFraction: farRim.widthFraction * 0.533,
                isMeasured: true,
                confidence: 0.90
            )
        }
        shortTrack.append(
            TrackedBallPoint(
                frameIndex: shortTrack.count,
                time: (shortTrack.last?.time ?? 1.0) + 0.06,
                point: NormalizedPoint(x: shortTarget.center.x, y: farRim.center.y - 0.015),
                vx: -0.45,
                vy: -0.5,
                widthFraction: farRim.widthFraction * 0.533,
                isMeasured: true,
                confidence: 0.90
            )
        )
        let shortFit = try XCTUnwrap(
            ShotPhysics.fitTimedTrajectory(
                points: shortTrack.map(\.timedPoint),
                rim: farRim,
                heightToWidthRatio: aspectRatio
            )
        )
        XCTAssertTrue(
            LiveShotAnalyzer.isCompleteShotAttempt(
                measured: shortTrack,
                fit: shortFit,
                rim: farRim,
                heightToWidthRatio: aspectRatio
            )
        )

        // Case 5: 리바운드 후 림에서 멀어지는 방향의 공 → 슛 아님(차단)
        let reboundTrack: [TrackedBallPoint] = fullTrack.reversed().enumerated().map { idx, pt in
            TrackedBallPoint(
                frameIndex: idx,
                time: Double(idx) / 30.0,
                point: pt.point,
                vx: 0.5,
                vy: 0,
                widthFraction: pt.widthFraction,
                isMeasured: true,
                confidence: 0.90
            )
        }
        XCTAssertFalse(
            LiveShotAnalyzer.isCompleteShotAttempt(
                measured: reboundTrack,
                fit: fullFit,
                rim: farRim,
                heightToWidthRatio: aspectRatio
            )
        )
    }

    // MARK: - 9. 연속 다중 슛(리바운드 → 패스/드리블 → 캐치/딥 → 후속 슛) 무중단 분리·집계 검증

    func testContinuousMultiShotSequenceExtractsAndCountsAllSubsequentShots() throws {
        let gymRim = RimCalibration(center: NormalizedPoint(x: 0.23, y: 0.54), widthFraction: 0.040)
        let scaleX = Double(gymRim.metersPerNormalizedX)
        let scaleY = Double(gymRim.metersPerNormalizedY(heightToWidthRatio: aspectRatio))
        let rwY = gymRim.widthFraction / aspectRatio
        let bw = gymRim.widthFraction * 0.533
        let fps = 60.0

        func makeDet(_ x: CGFloat, _ y: CGFloat) -> BallDetection {
            BallDetection(
                center: NormalizedPoint(x: x, y: y),
                widthFraction: bw,
                heightFraction: bw / aspectRatio,
                confidence: 0.92
            )
        }

        /// 시작 X에서 림 중심으로 지정 입사각으로 날아가는 60fps 포물선 점열 생성
        func generateShotArc(
            startX: Double,
            entryAngleDegrees: Double,
            startTime: Double,
            flightDuration: Double = 1.08
        ) -> [(time: Double, x: CGFloat, y: CGFloat)] {
            let dxMeters = (Double(gymRim.center.x) - startX) * scaleX // 음수(오른쪽→왼쪽)
            let vx = dxMeters / flightDuration
            let vyEntry = -abs(vx) * tan(entryAngleDegrees * .pi / 180.0)
            let totalFrames = Int((flightDuration + 0.16) * fps)

            return (0...totalFrames).map { i in
                let tFromStart = Double(i) / fps
                let tRelEntry = tFromStart - flightDuration
                let x = Double(gymRim.center.x) + (vx * tRelEntry) / scaleX
                let y = Double(gymRim.center.y) + (vyEntry * tRelEntry - 0.5 * ShotPhysics.gravity * tRelEntry * tRelEntry) / scaleY
                return (startTime + tFromStart, CGFloat(x), CGFloat(y))
            }
        }

        var frameIdx = 0

        // 1) 1번 슛 (단독 클린 궤적, 45°)
        var tracker = BallKalmanTracker(rim: gymRim, heightToWidthRatio: aspectRatio)
        let shot1Arc = generateShotArc(startX: 0.65, entryAngleDegrees: 45.0, startTime: 0.0)
        for pt in shot1Arc {
            XCTAssertNotNil(tracker.update(frameIndex: frameIdx, time: pt.time, detections: [makeDet(pt.x, pt.y)]))
            frameIdx += 1
        }
        let seg1 = LiveShotAnalyzer.extractLatestShotSegment(
            from: tracker.history,
            rim: gymRim,
            heightToWidthRatio: aspectRatio
        )
        let measured1 = seg1.filter(\.isMeasured)
        let fit1 = try XCTUnwrap(
            ShotPhysics.fitTimedTrajectory(
                points: measured1.filter { $0.point.y >= gymRim.center.y - gymRim.widthFraction * 0.20 }.map(\.timedPoint),
                rim: gymRim,
                heightToWidthRatio: aspectRatio
            )
        )
        XCTAssertEqual(fit1.entryAngleDegrees, 45.0, accuracy: 1.5)
        XCTAssertTrue(
            LiveShotAnalyzer.isCompleteShotAttempt(
                track: seg1,
                measured: measured1,
                fit: fit1,
                rim: gymRim,
                heightToWidthRatio: aspectRatio
            )
        )

        // 2) 리바운드(골대 밑) → 패스(0.22→0.65) → 캐치/딥(3프레임 손 가림) → 2번 슛(47°, 3프레임 그물 가림) 무중단 단일 트랙
        tracker.reset()
        var t = 3.0
        // 2-a) 골대 밑 리바운드 보유 (12프레임)
        for _ in 0..<12 {
            _ = tracker.update(frameIndex: frameIdx, time: t, detections: [makeDet(0.22, 0.36)])
            frameIdx += 1
            t += 1.0 / fps
        }
        // 2-b) 리바운더가 슈터(0.65)에게 패스 (패스 최고점 y=0.50 포함, 36프레임)
        for i in 1...36 {
            let u = CGFloat(i) / 36.0
            let x = 0.22 + (0.65 - 0.22) * u
            let y = 0.36 + 0.14 * sin(u * .pi)
            _ = tracker.update(frameIndex: frameIdx, time: t, detections: [makeDet(x, y)])
            frameIdx += 1
            t += 1.0 / fps
        }
        // 2-c) 슈터 캐치 후 딥 + 3프레임 손 가림(바닥/보유 4프레임 한계 이하라 트랙이 끊기지 않고 유지됨)
        let dipPoints: [(CGFloat, CGFloat)?] = [
            (0.65, 0.42), (0.65, 0.40), (0.65, 0.38), nil, nil, nil, (0.65, 0.37), (0.65, 0.39)
        ]
        for pt in dipPoints {
            let dets = pt.map { [makeDet($0.0, $0.1)] } ?? []
            XCTAssertNotNil(tracker.update(frameIndex: frameIdx, time: t, detections: dets))
            frameIdx += 1
            t += 1.0 / fps
        }
        // 2-c2) 슈터가 딥(0.39)에서 실제 릴리즈 높이(림 아래 y≈0.415)까지 들어올리는 셋업 상승(6프레임)
        let shot2Preview = generateShotArc(startX: 0.65, entryAngleDegrees: 47.0, startTime: t + 6.0 / fps)
        let release2Y = shot2Preview[0].y
        for i in 1...6 {
            let u = CGFloat(i) / 6.0
            let y = 0.39 + (release2Y - 0.39) * u
            XCTAssertNotNil(tracker.update(frameIndex: frameIdx, time: t, detections: [makeDet(0.65, y)]))
            frameIdx += 1
            t += 1.0 / fps
        }
        // 2-d) 2번 슛 발사 (47° 입사각, 림 통과 직전~그물 구간 3프레임 가림 포함)
        let shot2Arc = generateShotArc(startX: 0.65, entryAngleDegrees: 47.0, startTime: t)
        let rimFrame = Int(1.08 * fps)
        for (i, pt) in shot2Arc.enumerated() {
            let isRimOccluded = ((rimFrame - 1)...(rimFrame + 1)).contains(i)
            let dets = isRimOccluded ? [] : [makeDet(pt.x, pt.y)]
            XCTAssertNotNil(tracker.update(frameIndex: frameIdx, time: pt.time, detections: dets))
            frameIdx += 1
            t = pt.time + 1.0 / fps
        }

        // 전체 history는 골대 밑(0.22)에서 시작해 패스를 포함하지만, 슬라이싱 결과는 슈터 릴리즈(>0.50)만 분리해야 함
        XCTAssertLessThan(tracker.history.first?.point.x ?? 1.0, 0.30)
        let seg2 = LiveShotAnalyzer.extractLatestShotSegment(
            from: tracker.history,
            rim: gymRim,
            heightToWidthRatio: aspectRatio
        )
        let measured2 = seg2.filter(\.isMeasured)
        XCTAssertGreaterThan(measured2.first?.point.x ?? 0, 0.50, "리바운드·패스 구간이 잘리고 슈터 릴리즈부터 시작해야 함")
        let preRim2 = measured2.filter {
            $0.point.y >= gymRim.center.y - gymRim.widthFraction * 0.20
        }.map(\.timedPoint)
        let fit2 = try XCTUnwrap(
            ShotPhysics.fitTimedTrajectory(
                points: preRim2,
                rim: gymRim,
                heightToWidthRatio: aspectRatio
            )
        )
        XCTAssertEqual(fit2.entryAngleDegrees, 47.0, accuracy: 1.5)
        XCTAssertTrue(
            LiveShotAnalyzer.isCompleteShotAttempt(
                track: seg2,
                measured: measured2,
                fit: fit2,
                rim: gymRim,
                heightToWidthRatio: aspectRatio
            )
        )

        // 3) 리바운드 → 솔로 드리블 백(0.26→0.60) → 3번 슛(44°) 무중단 단일 트랙
        tracker.reset()
        t = 8.0
        for i in 0..<42 {
            let u = CGFloat(i) / 41.0
            let x = 0.26 + (0.60 - 0.26) * u
            let y = 0.28 + 0.08 * abs(sin(u * 3.0 * .pi)) // 3회 드리블 바운스
            _ = tracker.update(frameIndex: frameIdx, time: t, detections: [makeDet(x, y)])
            frameIdx += 1
            t += 1.0 / fps
        }
        // 3-a) 드리블 종료(0.28)에서 3번 슛 실제 릴리즈 높이(림 아래)까지 들어올림(6프레임)
        let shot3Preview = generateShotArc(startX: 0.60, entryAngleDegrees: 44.0, startTime: t + 6.0 / fps)
        let release3Y = shot3Preview[0].y
        for i in 1...6 {
            let u = CGFloat(i) / 6.0
            let y = 0.28 + (release3Y - 0.28) * u
            XCTAssertNotNil(tracker.update(frameIndex: frameIdx, time: t, detections: [makeDet(0.60, y)]))
            frameIdx += 1
            t += 1.0 / fps
        }
        let shot3Arc = generateShotArc(startX: 0.60, entryAngleDegrees: 44.0, startTime: t)
        for pt in shot3Arc {
            XCTAssertNotNil(tracker.update(frameIndex: frameIdx, time: pt.time, detections: [makeDet(pt.x, pt.y)]))
            frameIdx += 1
        }
        let seg3 = LiveShotAnalyzer.extractLatestShotSegment(
            from: tracker.history,
            rim: gymRim,
            heightToWidthRatio: aspectRatio
        )
        let measured3 = seg3.filter(\.isMeasured)
        XCTAssertGreaterThan(measured3.first?.point.x ?? 0, 0.48, "드리블 백 구간이 잘리고 3번 슛 릴리즈부터 시작해야 함")
        let preRim3 = measured3.filter {
            $0.point.y >= gymRim.center.y - gymRim.widthFraction * 0.20
        }.map(\.timedPoint)
        let fit3 = try XCTUnwrap(
            ShotPhysics.fitTimedTrajectory(
                points: preRim3,
                rim: gymRim,
                heightToWidthRatio: aspectRatio
            )
        )
        XCTAssertEqual(fit3.entryAngleDegrees, 44.0, accuracy: 1.5)
        XCTAssertTrue(
            LiveShotAnalyzer.isCompleteShotAttempt(
                track: seg3,
                measured: measured3,
                fit: fit3,
                rim: gymRim,
                heightToWidthRatio: aspectRatio
            )
        )
        XCTAssertLessThan(seg3.last?.point.y ?? 1.0, gymRim.center.y - rwY * 0.3)
    }

    // MARK: - 10. 림/백보드 맞고 튀어나간 노골(Rim-Bounce-Out Miss) 카운트 및 MISS 판정 검증

    func testRimBounceOutMissesAreCountedAndClassifiedAsMiss() throws {
        let gymRim = RimCalibration(center: NormalizedPoint(x: 0.23, y: 0.54), widthFraction: 0.040)
        let scaleX = Double(gymRim.metersPerNormalizedX)
        let scaleY = Double(gymRim.metersPerNormalizedY(heightToWidthRatio: aspectRatio))
        let rwX = gymRim.widthFraction
        let rwY = rwX / aspectRatio
        let bw = rwX * 0.533
        let fps = 60.0

        func makeIncoming(
            startX: Double,
            targetX: Double,
            targetY: Double,
            entryAngleDegrees: Double,
            flightDuration: Double
        ) -> [TrackedBallPoint] {
            let dxMeters = (targetX - startX) * scaleX
            let vx = dxMeters / flightDuration
            let vyEntry = -abs(vx) * tan(entryAngleDegrees * .pi / 180.0)
            let steps = Int(flightDuration * fps)
            return (0...steps).map { i in
                let t = Double(i) / fps
                let tRel = t - flightDuration
                let x = targetX + (vx * tRel) / scaleX
                let y = targetY + (vyEntry * tRel - 0.5 * ShotPhysics.gravity * tRel * tRel) / scaleY
                let vy = vyEntry - ShotPhysics.gravity * tRel
                return TrackedBallPoint(
                    frameIndex: i,
                    time: t,
                    point: NormalizedPoint(x: CGFloat(x), y: CGFloat(y)),
                    vx: CGFloat(vx / scaleX),
                    vy: CGFloat(vy / scaleY),
                    widthFraction: bw,
                    isMeasured: true,
                    confidence: 0.92
                )
            }
        }

        // 시나리오 A: 앞림 상단(y = rim + 0.48*rwY)에 맞고 위로·슈터 쪽(x = 0.59, 출발점 0.58보다 뒤!)으로 크게 튀어나가
        // 그물 하단(0.458) 아래로 내려가지 않은 채 리바운더가 공중(y = 0.50)에서 캐치하는 노골
        let frontImpactX = Double(gymRim.center.x + rwX * 0.55)
        let frontImpactY = Double(gymRim.center.y + rwY * 0.48)
        var trackA = makeIncoming(
            startX: 0.58,
            targetX: frontImpactX,
            targetY: frontImpactY,
            entryAngleDegrees: 45.0,
            flightDuration: 1.00
        )
        let tImpactA = trackA.last!.time
        let bounceStepsA = 24 // 0.40초 동안 위로 솟았다가 x=0.59, y=0.50까지 반발
        for k in 1...bounceStepsA {
            let u = Double(k) / Double(bounceStepsA)
            let bx = frontImpactX + (0.59 - frontImpactX) * u
            let by = frontImpactY + 0.08 * sin(u * .pi) - 0.07 * u * u // 최저 y ≈ 0.504 (> 그물 하단 0.458)
            trackA.append(
                TrackedBallPoint(
                    frameIndex: trackA.count,
                    time: tImpactA + Double(k) / fps,
                    point: NormalizedPoint(x: CGFloat(bx), y: CGFloat(by)),
                    vx: CGFloat((0.59 - frontImpactX) / 0.40),
                    vy: 0,
                    widthFraction: bw,
                    isMeasured: true,
                    confidence: 0.90
                )
            )
        }

        XCTAssertTrue(
            LiveShotAnalyzer.shouldFinalizeEarlyTrack(
                history: trackA,
                rim: gymRim,
                heightToWidthRatio: aspectRatio
            ),
            "그물 하단 아래로 떨어지지 않더라도 림 충돌 후 외곽 이탈 시 조기 확정되어야 함"
        )
        let preRimA = LiveShotAnalyzer.incomingFlightPoints(
            from: trackA,
            rim: gymRim,
            heightToWidthRatio: aspectRatio
        )
        XCTAssertLessThan(preRimA.last?.point.x ?? 1.0, gymRim.center.x + rwX * 1.2)
        let fitA = try XCTUnwrap(
            ShotPhysics.fitTimedTrajectory(
                points: preRimA,
                rim: gymRim,
                heightToWidthRatio: aspectRatio
            )
        )
        // targetY가 림 평면보다 +0.48*rwY 높으므로 림 평면(y = rim.center.y)에서의 해석적 입사각과 비교
        let vxA = abs((frontImpactX - 0.58) * scaleX / 1.00)
        let vyTargetA = vxA * tan(45.0 * .pi / 180.0)
        let expectedAngleA = atan(sqrt(vyTargetA * vyTargetA + 2 * ShotPhysics.gravity * (frontImpactY - Double(gymRim.center.y)) * scaleY) / vxA) * 180.0 / .pi
        XCTAssertEqual(fitA.entryAngleDegrees, expectedAngleA, accuracy: 0.5)
        XCTAssertTrue(
            LiveShotAnalyzer.isCompleteShotAttempt(
                track: trackA,
                measured: trackA,
                fit: fitA,
                rim: gymRim,
                heightToWidthRatio: aspectRatio
            )
        )
        let decisionA = HybridGoalClassifier.classify(track: trackA, rim: gymRim, netMotionRatio: 1.4)
        XCTAssertFalse(decisionA.made)

        // 시나리오 B: 백보드 스퀘어 상단(y = rim + 0.80*rwY) 맞고 옆으로 강하게 튀어나가는 뱅크 노골
        let boardImpactX = Double(gymRim.center.x - rwX * 0.35)
        let boardImpactY = Double(gymRim.center.y + rwY * 0.80)
        var trackB = makeIncoming(
            startX: 0.62,
            targetX: boardImpactX,
            targetY: boardImpactY,
            entryAngleDegrees: 46.0,
            flightDuration: 1.02
        )
        let tImpactB = trackB.last!.time
        let bounceStepsB = 18 // 0.30초 동안 x = 0.36, y = 0.52로 반발 이탈
        for k in 1...bounceStepsB {
            let u = Double(k) / Double(bounceStepsB)
            let bx = boardImpactX + (0.36 - boardImpactX) * u
            let by = boardImpactY + 0.03 * sin(u * .pi) - 0.08 * u * u
            trackB.append(
                TrackedBallPoint(
                    frameIndex: trackB.count,
                    time: tImpactB + Double(k) / fps,
                    point: NormalizedPoint(x: CGFloat(bx), y: CGFloat(by)),
                    vx: CGFloat((0.36 - boardImpactX) / 0.30),
                    vy: -0.3,
                    widthFraction: bw,
                    isMeasured: true,
                    confidence: 0.90
                )
            )
        }

        XCTAssertTrue(
            LiveShotAnalyzer.shouldFinalizeEarlyTrack(
                history: trackB,
                rim: gymRim,
                heightToWidthRatio: aspectRatio
            )
        )
        let preRimB = LiveShotAnalyzer.incomingFlightPoints(
            from: trackB,
            rim: gymRim,
            heightToWidthRatio: aspectRatio
        )
        let fitB = try XCTUnwrap(
            ShotPhysics.fitTimedTrajectory(
                points: preRimB,
                rim: gymRim,
                heightToWidthRatio: aspectRatio
            )
        )
        let vxB = abs((boardImpactX - 0.62) * scaleX / 1.02)
        let vyTargetB = vxB * tan(46.0 * .pi / 180.0)
        let expectedAngleB = atan(sqrt(vyTargetB * vyTargetB + 2 * ShotPhysics.gravity * (boardImpactY - Double(gymRim.center.y)) * scaleY) / vxB) * 180.0 / .pi
        XCTAssertEqual(fitB.entryAngleDegrees, expectedAngleB, accuracy: 0.5)
        XCTAssertTrue(
            LiveShotAnalyzer.isCompleteShotAttempt(
                track: trackB,
                measured: trackB,
                fit: fitB,
                rim: gymRim,
                heightToWidthRatio: aspectRatio
            )
        )
        let decisionB = HybridGoalClassifier.classify(track: trackB, rim: gymRim, netMotionRatio: 1.3)
        XCTAssertFalse(decisionB.made)

        // 시나리오 C: Rim-Bounce-In 골은 림 위에서 튀어 오르는 도중 조기 절단되면 안 되고, 그물 하단 통과 후에만 확정되어야 함
        var bounceInTrack = makeIncoming(
            startX: 0.60,
            targetX: Double(gymRim.center.x + rwX * 0.35),
            targetY: Double(gymRim.center.y + rwY * 0.25),
            entryAngleDegrees: 45.0,
            flightDuration: 1.00
        )
        let tRimIn = bounceInTrack.last!.time
        // 림 위(x ≈ rim ± 0.4*rwX)에서 0.25초 동안 위로 살짝 튀어 오르는 중 → 아직 조기 확정 불가
        for k in 1...15 {
            let u = Double(k) / 15.0
            let bx = Double(gymRim.center.x) + Double(rwX) * (0.35 - 0.30 * u)
            let by = Double(gymRim.center.y) + Double(rwY) * (0.25 + 0.55 * sin(u * .pi))
            bounceInTrack.append(
                TrackedBallPoint(
                    frameIndex: bounceInTrack.count,
                    time: tRimIn + Double(k) / fps,
                    point: NormalizedPoint(x: CGFloat(bx), y: CGFloat(by)),
                    vx: -0.05,
                    vy: 0.1,
                    widthFraction: bw,
                    isMeasured: true,
                    confidence: 0.91
                )
            )
        }
        XCTAssertFalse(
            LiveShotAnalyzer.shouldFinalizeEarlyTrack(
                history: bounceInTrack,
                rim: gymRim,
                heightToWidthRatio: aspectRatio
            ),
            "Rim-Bounce-In 골은 림 위에서 튀어 오르는 도중 조기 확정되면 안 됨"
        )
        // 이후 그물 중앙으로 통과해 그물 하단 아래(y < rim - 1.15*rwY)까지 내려오면 조기 확정
        let tAfterPop = bounceInTrack.last!.time
        for k in 1...10 {
            let u = Double(k) / 10.0
            let by = Double(gymRim.center.y) + Double(rwY) * (0.20 - 1.55 * u)
            bounceInTrack.append(
                TrackedBallPoint(
                    frameIndex: bounceInTrack.count,
                    time: tAfterPop + Double(k) / fps,
                    point: NormalizedPoint(x: gymRim.center.x, y: CGFloat(by)),
                    vx: 0,
                    vy: -0.8,
                    widthFraction: bw,
                    isMeasured: true,
                    confidence: 0.91
                )
            )
        }
        XCTAssertTrue(
            LiveShotAnalyzer.shouldFinalizeEarlyTrack(
                history: bounceInTrack,
                rim: gymRim,
                heightToWidthRatio: aspectRatio
            )
        )
    }

    // MARK: - 11. 림 맞고 나간 공의 2차 AI 덮어쓰기 차단(Hard Veto) 및 외곽 비껴감 MISS 검증

    func testRimBounceAndOuterGlanceNeverMisclassifiedAsGoal() {
        let gymRim = RimCalibration(center: NormalizedPoint(x: 0.23, y: 0.54), widthFraction: 0.040)
        let halfRim = gymRim.widthFraction * 0.5
        let rwY = gymRim.widthFraction / aspectRatio
        let bw = gymRim.widthFraction * 0.533
        let fps = 60.0

        // 케이스 1: 림 맞고 튕겨 나간 트랙 + 림 충격으로 그물 흔들림(3.5x) + 2차 AI 오탐(pML = 0.96)
        // → 기본 비중(0.45)과 높은 비중(0.70) 모두에서 하드 비토로 반드시 MISS여야 함
        let bounceTrack = makeCrossingTrack(
            ballWidthFraction: rim.widthFraction * 0.533,
            postVxFactor: 1.0,
            bounceUp: true
        )
        for weight in [0.45, 0.70] {
            var cfg = HybridGoalConfig()
            cfg.mlFusionWeight = weight
            let decision = HybridGoalClassifier.classify(
                track: bounceTrack,
                rim: rim,
                netMotionRatio: 3.5,
                mlMadeProbability: 0.96,
                config: cfg,
                heightToWidthRatio: aspectRatio
            )
            XCTAssertTrue(decision.bouncedOut)
            XCTAssertFalse(decision.made, "물리적 림 튕김이 확인된 노골은 2차 AI(96%)로 덮어쓰면 안 됨 (weight=\(weight))")
        }

        // 케이스 2: 앞림 바깥쪽(1.20×림반지름)을 맞고 위로 튀지 않은 채 그물 옆으로 감속하며 비껴 떨어지는 실측 노골
        let outerGlanceCoords: [(CGFloat, CGFloat)] = [
            (gymRim.center.x + halfRim * 2.2, gymRim.center.y + rwY * 0.60),
            (gymRim.center.x + halfRim * 1.8, gymRim.center.y + rwY * 0.35),
            (gymRim.center.x + halfRim * 1.4, gymRim.center.y + rwY * 0.12),
            (gymRim.center.x + halfRim * 1.20, gymRim.center.y - rwY * 0.08), // 림 외경 바깥 통과
            (gymRim.center.x + halfRim * 1.28, gymRim.center.y - rwY * 0.32),
            (gymRim.center.x + halfRim * 1.42, gymRim.center.y - rwY * 0.60),
            (gymRim.center.x + halfRim * 1.60, gymRim.center.y - rwY * 0.92),
        ]
        let outerGlanceTrack: [TrackedBallPoint] = outerGlanceCoords.enumerated().map { idx, pt in
            TrackedBallPoint(
                frameIndex: idx,
                time: Double(idx) / fps,
                point: NormalizedPoint(x: pt.0, y: pt.1),
                vx: -0.2,
                vy: -0.5,
                widthFraction: bw,
                isMeasured: true,
                confidence: 0.91
            )
        }
        let glanceDecision = HybridGoalClassifier.classify(
            track: outerGlanceTrack,
            rim: gymRim,
            netMotionRatio: 2.8,
            mlMadeProbability: 0.90,
            config: HybridGoalConfig(),
            heightToWidthRatio: aspectRatio
        )
        XCTAssertFalse(glanceDecision.rimCrossingOK)
        XCTAssertFalse(glanceDecision.made)

        // 케이스 3: 60fps 완만한 누적 상승 바운스(+0.004/frame × 10 = +0.040) 및 카메라 쪽 Z축 반발(공 크기 1.32배 증가) 후 허공 낙하
        var depthBounceTrack: [TrackedBallPoint] = []
        let preBouncePts: [(CGFloat, CGFloat)] = [
            (gymRim.center.x + 0.10, gymRim.center.y + rwY * 1.20),
            (gymRim.center.x + 0.06, gymRim.center.y + rwY * 0.95),
            (gymRim.center.x + 0.03, gymRim.center.y + rwY * 0.60),
            (gymRim.center.x + 0.01, gymRim.center.y + rwY * 0.25),
            (gymRim.center.x + 0.005, gymRim.center.y + rwY * 0.10), // 림 상단 충돌 최저점
        ]
        for pt in preBouncePts {
            depthBounceTrack.append(
                TrackedBallPoint(
                    frameIndex: depthBounceTrack.count,
                    time: Double(depthBounceTrack.count) / fps,
                    point: NormalizedPoint(x: pt.0, y: pt.1),
                    vx: -0.5,
                    vy: -0.6,
                    widthFraction: bw,
                    isMeasured: true,
                    confidence: 0.92
                )
            )
        }
        // 10프레임 동안 프레임당 +0.004씩 완만하게 위로 솟으며 카메라 쪽으로 튀어 공 크기 증가
        for k in 1...10 {
            let y = gymRim.center.y + rwY * 0.10 + CGFloat(k) * 0.004
            depthBounceTrack.append(
                TrackedBallPoint(
                    frameIndex: depthBounceTrack.count,
                    time: Double(depthBounceTrack.count) / fps,
                    point: NormalizedPoint(x: gymRim.center.x + 0.004, y: y),
                    vx: 0,
                    vy: 0.24,
                    widthFraction: bw * 1.28,
                    isMeasured: true,
                    confidence: 0.90
                )
            )
        }
        // 이후 2D x ≈ rim.center.x 그대로 허공(카메라 앞쪽)으로 낙하
        for k in 1...8 {
            let y = gymRim.center.y + rwY * 0.10 + 0.040 - CGFloat(k) * 0.016
            depthBounceTrack.append(
                TrackedBallPoint(
                    frameIndex: depthBounceTrack.count,
                    time: Double(depthBounceTrack.count) / fps,
                    point: NormalizedPoint(x: gymRim.center.x + 0.003, y: y),
                    vx: 0,
                    vy: -0.9,
                    widthFraction: bw * 1.32,
                    isMeasured: true,
                    confidence: 0.90
                )
            )
        }
        let depthDecision = HybridGoalClassifier.classify(
            track: depthBounceTrack,
            rim: gymRim,
            netMotionRatio: 2.5,
            mlMadeProbability: 0.88,
            config: HybridGoalConfig(),
            heightToWidthRatio: aspectRatio
        )
        XCTAssertTrue(depthDecision.bouncedOut)
        XCTAssertFalse(depthDecision.made)

        // 케이스 4: 기본 융합 비중(0.70) 복원 확인 및 정상 스위시 골 보존 확인
        XCTAssertEqual(HybridGoalConfig().mlFusionWeight, 0.70, accuracy: 1e-6)
        let defaultTuningWeight = Tuning.items.first { $0.id == "aiGoalWeight" }?.defaultValue
        XCTAssertEqual(defaultTuningWeight ?? -1, 0.70, accuracy: 1e-6)

        let swishTrack = makeCrossingTrack(
            ballWidthFraction: rim.widthFraction * 0.533,
            postVxFactor: 0.40,
            bounceUp: false
        )
        let swishDecision = HybridGoalClassifier.classify(
            track: swishTrack,
            rim: rim,
            netMotionRatio: 2.8,
            mlMadeProbability: 0.85,
            config: HybridGoalConfig(),
            heightToWidthRatio: aspectRatio
        )
        XCTAssertTrue(swishDecision.made)
    }

    // MARK: - 12. 상공 바운딩박스 흔들림 시 정점 절단 방지(27.8° 직선 회귀) 및 포물선+림반발 복합 궤적 검증

    func testApexJitterPreservesFullParabolaAndDrawsRimBounceTail() throws {
        let gymRim = RimCalibration(center: NormalizedPoint(x: 0.23, y: 0.52), widthFraction: 0.038)
        let scaleX = Double(gymRim.metersPerNormalizedX)
        let scaleY = Double(gymRim.metersPerNormalizedY(heightToWidthRatio: aspectRatio))
        let rwX = gymRim.widthFraction
        let rwY = rwX / aspectRatio
        let bw = rwX * 0.533
        let fps = 60.0

        let startX = 0.85
        let impactX = Double(gymRim.center.x + rwX * 0.45)
        let impactY = Double(gymRim.center.y + rwY * 0.40)
        let flightDuration = 1.12
        let dxMeters = (impactX - startX) * scaleX
        let vx = dxMeters / flightDuration
        let vyImpact = -abs(vx) * tan(44.0 * .pi / 180.0)
        let steps = Int(flightDuration * fps)

        var track: [TrackedBallPoint] = []
        for i in 0...steps {
            let t = Double(i) / fps
            let tRel = t - flightDuration
            var x = impactX + (vx * tRel) / scaleX
            var y = impactY + (vyImpact * tRel - 0.5 * ShotPhysics.gravity * tRel * tRel) / scaleY

            // 정점 직전 상공(i = 32, 33)에 천장 조명 바운딩박스 지터(+0.009 수평 역행, -0.010 처짐) 주입
            if i == 32 || i == 33 {
                x += 0.009
                y -= 0.010
            }

            track.append(
                TrackedBallPoint(
                    frameIndex: i,
                    time: t,
                    point: NormalizedPoint(x: CGFloat(x), y: CGFloat(y)),
                    vx: CGFloat(vx / scaleX),
                    vy: CGFloat((vyImpact - ShotPhysics.gravity * tRel) / scaleY),
                    widthFraction: bw,
                    isMeasured: true,
                    confidence: 0.91
                )
            )
        }

        // 림 충돌 후 우측 코트(x = 0.36, y = 0.46)로 튀어나가는 18프레임 반발 꼬리 추가
        let tImpact = track.last!.time
        for k in 1...18 {
            let u = Double(k) / 18.0
            let bx = impactX + (0.36 - impactX) * u
            let by = impactY + 0.05 * sin(u * .pi) - 0.09 * u * u
            track.append(
                TrackedBallPoint(
                    frameIndex: track.count,
                    time: tImpact + Double(k) / fps,
                    point: NormalizedPoint(x: CGFloat(bx), y: CGFloat(by)),
                    vx: CGFloat((0.36 - impactX) / 0.30),
                    vy: 0,
                    widthFraction: bw,
                    isMeasured: true,
                    confidence: 0.90
                )
            )
        }

        // 1) 정점 부근 지터로 상승 구간이 잘리지 않고 슈터 출발점(>0.78)이 온전히 보존되어야 함
        let seg = LiveShotAnalyzer.extractLatestShotSegment(
            from: track,
            rim: gymRim,
            heightToWidthRatio: aspectRatio
        )
        XCTAssertGreaterThan(seg.first?.point.x ?? 0, 0.78, "상공 천장 조명 지터로 상승 포물선이 잘리면 안 됨")

        // 2) 림 충돌 직전 순수 포물선으로 27.8° 직선이 아닌 정상 입사각을 복원해야 함
        let preRim = LiveShotAnalyzer.incomingFlightPoints(
            from: seg,
            rim: gymRim,
            heightToWidthRatio: aspectRatio
        )
        let fit = try XCTUnwrap(
            ShotPhysics.fitTimedTrajectory(
                points: preRim,
                rim: gymRim,
                heightToWidthRatio: aspectRatio
            )
        )
        let vyRim = sqrt(vyImpact * vyImpact + 2 * ShotPhysics.gravity * (impactY - Double(gymRim.center.y)) * scaleY)
        let expectedAngle = atan(vyRim / abs(vx)) * 180.0 / .pi
        XCTAssertEqual(fit.entryAngleDegrees, expectedAngle, accuracy: 1.5)

        // 3) 화면 표시 경로가 '슈터 출발 → 정점 → 림 충돌점 → 튕겨 나간 반발 꼬리' 복합 궤적이어야 함
        let displayPath = LiveShotAnalyzer.buildDisplayTrajectoryPath(
            shotTrack: seg,
            preRimPoints: preRim,
            fit: fit,
            rim: gymRim,
            made: false
        )
        XCTAssertGreaterThan(displayPath.first?.x ?? 0, 0.78)
        let maxY = displayPath.map(\.y).max() ?? 0
        let minX = displayPath.map(\.x).min() ?? 1.0
        XCTAssertGreaterThan(maxY, 0.68)
        XCTAssertLessThan(minX, 0.26)
        XCTAssertGreaterThan(displayPath.last?.x ?? 0, 0.33, "림 충돌 후 튕겨 나간 반발 꼬리가 이어져야 함")
    }

    private func makeTestPixelBuffer(
        width: Int,
        height: Int,
        rim: RimCalibration,
        orientation: CGImagePropertyOrientation,
        spikeBright: Bool,
        spikeDim: Bool
    ) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            nil,
            &pixelBuffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixelBuffer)

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)

        // 배경 균일 회색(40)으로 채우기
        for y in 0..<height {
            let row = base.advanced(by: y * bytesPerRow)
            for x in 0..<width {
                let off = x * 4
                row[off] = 40
                row[off + 1] = 40
                row[off + 2] = 40
                row[off + 3] = 255
            }
        }

        // 그물 ROI 중심에 밝기 변화 주입 (orientation=.down 좌표 변환 적용)
        if spikeBright || spikeDim {
            let val: UInt8 = spikeBright ? 210 : 75
            let netVisionY = Double(rim.center.y - rim.widthFraction * 0.55)
            let netVisionX = Double(rim.center.x)
            let raw = NetMotionAnalyzer.rawBufferPoint(visionX: netVisionX, visionY: netVisionY, orientation: orientation)
            let cx = Int((raw.x * Double(width - 1)).rounded())
            let cy = Int((raw.y * Double(height - 1)).rounded())
            for y in max(0, cy - 12)..<min(height, cy + 12) {
                let row = base.advanced(by: y * bytesPerRow)
                for x in max(0, cx - 12)..<min(width, cx + 12) {
                    let off = x * 4
                    row[off] = val
                    row[off + 1] = val
                    row[off + 2] = val
                }
            }
        }
        return buffer
    }

    // MARK: - Helpers

    private func makeSyntheticShot(
        entryAngleDegrees: Double,
        direction: Double,
        targetRim: RimCalibration? = nil
    ) -> [TimedBallPoint] {
        let activeRim = targetRim ?? rim
        let scaleX = Double(activeRim.metersPerNormalizedX)
        let scaleY = Double(activeRim.metersPerNormalizedY(heightToWidthRatio: aspectRatio))
        let vx = 4.5 * direction
        let vyEntry = -abs(vx) * tan(entryAngleDegrees * .pi / 180.0)

        return (0..<12).map { i in
            let tRelEntry = -0.80 + Double(i) * (0.75 / 11.0)
            let dxMeters = vx * tRelEntry
            let dyMeters = vyEntry * tRelEntry - 0.5 * ShotPhysics.gravity * tRelEntry * tRelEntry
            let x = Double(activeRim.center.x) + dxMeters / scaleX
            let y = Double(activeRim.center.y) + dyMeters / scaleY
            return TimedBallPoint(
                time: tRelEntry + 1.0,
                point: NormalizedPoint(x: CGFloat(x), y: CGFloat(y))
            )
        }
    }

    private func makeCrossingTrack(
        ballWidthFraction: CGFloat,
        postVxFactor: Double,
        bounceUp: Bool
    ) -> [TrackedBallPoint] {
        let fps = 60.0
        var x = Double(rim.center.x) - 0.05
        var y = Double(rim.center.y) + 0.05 / Double(aspectRatio)
        var vx = 0.60
        var vy = -0.60 / Double(aspectRatio)

        return (0..<10).map { i in
            let t = Double(i) / fps
            if i == 5 {
                if bounceUp {
                    vy = 0.45 / Double(aspectRatio)
                    vx = 0.70
                } else {
                    vx *= postVxFactor
                    vy = -0.48 / Double(aspectRatio)
                }
            }
            x += vx / fps
            y += vy / fps
            return TrackedBallPoint(
                frameIndex: i,
                time: t,
                point: NormalizedPoint(x: CGFloat(x), y: CGFloat(y)),
                vx: CGFloat(vx),
                vy: CGFloat(vy),
                widthFraction: ballWidthFraction,
                isMeasured: true,
                confidence: 0.9
            )
        }
    }
}
