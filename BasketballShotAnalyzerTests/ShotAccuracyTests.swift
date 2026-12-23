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
