import CoreGraphics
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
