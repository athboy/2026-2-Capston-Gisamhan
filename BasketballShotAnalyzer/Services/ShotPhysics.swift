import CoreGraphics
import Foundation

/// 시간 스탬프가 포함된 정규화 공 중심 좌표 (Vision 좌하단 원점, y 위로 증가)
struct TimedBallPoint: Equatable, Sendable {
    let time: Double
    let point: NormalizedPoint
}

/// 궤적에서 역산한 중력가속도(g ≈ 9.81 m/s²) 기반 물리 타당성 검증 결과
struct PhysicsSanityCheck: Equatable, Sendable {
    let measuredGravityMetersPerSecondSquared: Double
    let gravityErrorPercent: Double
    let isValid: Bool
}

/// 시간축 포함 포물선 피팅 및 물리 검증 결과
struct TimedTrajectoryFit: Equatable, Sendable {
    let a: CGFloat
    let b: CGFloat
    let c: CGFloat
    let entryAngleDegrees: Double
    let crossingX: CGFloat
    let spatialRMSNormalized: Double
    let sanityCheck: PhysicsSanityCheck?
}

enum ShotPhysics {
    static let gravity = 9.80665
    static let standardTargetAngle = 45.0

    static func entryAngle(a: CGFloat, b: CGFloat, rimX: CGFloat, heightToWidthRatio: CGFloat) -> Double? {
        let slope = heightToWidthRatio * (2 * a * rimX + b)
        guard slope.isFinite else { return nil }
        return atan(abs(Double(slope))) * 180 / .pi
    }

    /// 시간순 공 중심 좌표들로부터 공간 포물선(입사각)과 시간축 포물선(중력가속도 역산)을 동시 계산한다.
    /// - Note: Vision 정규화 좌표계(좌하단 원점, y 위로 증가)를 가정하며 `heightToWidthRatio`로 종횡비를 보정한다.
    static func fitTimedTrajectory(
        points: [TimedBallPoint],
        rim: RimCalibration,
        heightToWidthRatio: CGFloat,
        gravityTolerancePercent: Double = 15.0
    ) -> TimedTrajectoryFit? {
        guard points.count >= 4, heightToWidthRatio > 0 else { return nil }
        let ordered = points.sorted { $0.time < $1.time }
        let xs = ordered.map { Double($0.point.x) }
        let ys = ordered.map { Double($0.point.y) }

        guard let (a, b, c) = fitQuadratic(xs: xs, ys: ys), a < -1e-6 else { return nil }

        // 공간 포물선 RMS 잔차
        let mse = zip(xs, ys).reduce(0.0) { acc, pair in
            let pred = a * pair.0 * pair.0 + b * pair.0 + c
            let diff = pair.1 - pred
            return acc + diff * diff
        } / Double(ordered.count)
        let rms = mse.squareRoot()

        // 림 높이(y = rim.center.y)에서 하강 방향 교차점 계산
        let rimY = Double(rim.center.y)
        let direction: Double = (xs.last! - xs.first!) >= 0 ? 1.0 : -1.0
        let disc = b * b - 4 * a * (c - rimY)
        let crossingX: Double
        if disc >= 0 {
            let root = disc.squareRoot()
            let candidates = [(-b + root) / (2 * a), (-b - root) / (2 * a)]
            crossingX = candidates.first { (2 * a * $0 + b) * direction < 0 } ?? Double(rim.center.x)
        } else {
            crossingX = Double(rim.center.x)
        }

        guard let angle = entryAngle(
            a: CGFloat(a),
            b: CGFloat(b),
            rimX: CGFloat(crossingX),
            heightToWidthRatio: heightToWidthRatio
        ) else { return nil }

        // 시간축 기반 중력가속도 역산: y_m(t) = -0.5 * g * t^2 + vy0 * t + y0
        let t0 = ordered[0].time
        let ts = ordered.map { $0.time - t0 }
        let scaleY = Double(rim.metersPerNormalizedY(heightToWidthRatio: heightToWidthRatio))
        let ysMeters = ys.map { $0 * scaleY }

        var sanity: PhysicsSanityCheck? = nil
        if let duration = ts.last, duration > 0.05,
           let (ayT, _, _) = fitQuadratic(xs: ts, ys: ysMeters) {
            let measuredG = -2.0 * ayT
            if measuredG.isFinite, measuredG > 0 {
                let errPct = abs(measuredG - gravity) / gravity * 100.0
                sanity = PhysicsSanityCheck(
                    measuredGravityMetersPerSecondSquared: measuredG,
                    gravityErrorPercent: errPct,
                    isValid: errPct <= gravityTolerancePercent
                )
            }
        }

        return TimedTrajectoryFit(
            a: CGFloat(a),
            b: CGFloat(b),
            c: CGFloat(c),
            entryAngleDegrees: angle,
            crossingX: CGFloat(crossingX),
            spatialRMSNormalized: rms,
            sanityCheck: sanity
        )
    }

    /// 최소제곱 2차 다항식 회귀 (y = a*x^2 + b*x + c) — 3x3 정규방정식 가우스 소거법
    static func fitQuadratic(xs: [Double], ys: [Double]) -> (a: Double, b: Double, c: Double)? {
        guard xs.count == ys.count, xs.count >= 3 else { return nil }
        let n = Double(xs.count)
        var s1 = 0.0, s2 = 0.0, s3 = 0.0, s4 = 0.0
        var sy = 0.0, sxy = 0.0, sx2y = 0.0
        for (x, y) in zip(xs, ys) {
            let x2 = x * x
            s1 += x
            s2 += x2
            s3 += x2 * x
            s4 += x2 * x2
            sy += y
            sxy += x * y
            sx2y += x2 * y
        }

        var m: [[Double]] = [
            [s4, s3, s2, sx2y],
            [s3, s2, s1, sxy],
            [s2, s1, n, sy]
        ]

        // 부분 피벗팅 가우스 소거
        for col in 0..<3 {
            var pivot = col
            for row in (col + 1)..<3 where abs(m[row][col]) > abs(m[pivot][col]) {
                pivot = row
            }
            guard abs(m[pivot][col]) > 1e-12 else { return nil }
            if pivot != col { m.swapAt(col, pivot) }

            let div = m[col][col]
            for j in col..<4 { m[col][j] /= div }
            for row in 0..<3 where row != col {
                let factor = m[row][col]
                for j in col..<4 { m[row][j] -= factor * m[col][j] }
            }
        }

        let a = m[0][3], b = m[1][3], c = m[2][3]
        guard a.isFinite, b.isFinite, c.isFinite else { return nil }
        return (a, b, c)
    }

    static func dynamicEstimate(
        a: CGFloat,
        b: CGFloat,
        releasePoint: NormalizedPoint,
        wrist: WristObservation?,
        rim: RimCalibration,
        heightToWidthRatio: CGFloat
    ) -> PhysicalEstimate? {
        let correctedRelease = correctedReleasePoint(
            trajectoryRelease: releasePoint,
            wrist: wrist
        )
        let scaleX = rim.metersPerNormalizedX
        let scaleY = rim.metersPerNormalizedY(heightToWidthRatio: heightToWidthRatio)
        let coefficientInMeters = Double(a * scaleY / (scaleX * scaleX))

        // A downward-opening parabola in Vision's bottom-left coordinate system has a < 0.
        guard coefficientInMeters < -0.000_001 else { return nil }
        let horizontalSpeed = sqrt(gravity / (-2 * coefficientInMeters))
        let shotDistance = Double(abs(rim.center.x - correctedRelease.point.x) * scaleX)
        guard shotDistance > 0.5, horizontalSpeed.isFinite, horizontalSpeed > 0.1 else { return nil }

        let releaseHeight = Double(
            3.05 + (correctedRelease.point.y - rim.center.y) * scaleY
        )
        let verticalDifference = 3.05 - releaseHeight
        let ballisticTerm = gravity * shotDistance * shotDistance / (2 * horizontalSpeed * horizontalSpeed)
        let discriminant = shotDistance * shotDistance - 4 * ballisticTerm * (ballisticTerm + verticalDifference)
        guard discriminant >= 0, ballisticTerm > 0 else { return nil }

        let roots = [
            (shotDistance + sqrt(discriminant)) / (2 * ballisticTerm),
            (shotDistance - sqrt(discriminant)) / (2 * ballisticTerm)
        ].filter { $0 > 0 && $0.isFinite }
        guard let launchTangent = roots.max() else { return nil }

        let entrySlope = launchTangent - gravity * shotDistance / (horizontalSpeed * horizontalSpeed) * (1 + launchTangent * launchTangent)
        let entryAngle = atan(abs(entrySlope)) * 180 / .pi
        guard entryAngle.isFinite else { return nil }

        return PhysicalEstimate(
            releaseHeightMeters: releaseHeight,
            shotDistanceMeters: shotDistance,
            horizontalSpeedMetersPerSecond: horizontalSpeed,
            targetEntryAngle: min(max(entryAngle, 35), 60),
            usedWristCorrection: correctedRelease.usedWristCorrection
        )
    }

    private static func correctedReleasePoint(
        trajectoryRelease: NormalizedPoint,
        wrist: WristObservation?
    ) -> (point: NormalizedPoint, usedWristCorrection: Bool) {
        guard let wrist, wrist.confidence >= 0.5,
              trajectoryRelease.distance(to: wrist.point) < 0.18 else {
            return (trajectoryRelease, false)
        }

        // The ball's detected start is more reliable for the horizontal component;
        // the wrist stabilizes the release-height estimate when the ball overlaps the hand.
        return (
            NormalizedPoint(
                x: trajectoryRelease.x * 0.65 + wrist.point.x * 0.35,
                y: trajectoryRelease.y * 0.55 + wrist.point.y * 0.45
            ),
            true
        )
    }
}
