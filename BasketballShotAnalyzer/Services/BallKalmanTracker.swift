import CoreGraphics
import Foundation

/// 단일 프레임에서 객체 탐지기(Core ML YOLO)가 검출한 농구공 바운딩박스.
/// 좌표계: Vision 정규화 좌표(0~1, 좌하단 원점, y 위로 증가).
struct BallDetection: Equatable, Sendable {
    let center: NormalizedPoint
    let widthFraction: CGFloat
    let heightFraction: CGFloat
    let confidence: Float
}

/// Kalman 추적기가 확정한 프레임별 공 상태.
struct TrackedBallPoint: Equatable, Sendable {
    let frameIndex: Int
    let time: Double
    let point: NormalizedPoint
    let vx: CGFloat
    let vy: CGFloat
    let widthFraction: CGFloat
    let isMeasured: Bool
    let confidence: Float

    var timedPoint: TimedBallPoint {
        TimedBallPoint(time: time, point: point)
    }
}

/// 중력 가속도를 반영한 2D Kalman Filter 농구공 추적기.
///
/// - 좌표계: Vision 정규화 좌표(0~1, 좌하단 원점, y 위로 증가)
/// - 중력 가속도는 y 아래쪽 음수(-g_normY)로 작용한다.
/// - 림/백보드/그물 겹침 구간에서는 가림 허용 프레임(`maxRimZoneMissedFrames`, 60fps 기준 약 0.40초)을
///   넉넉히 유지하고 수평 관성 속도를 감쇠해 뱅크샷·림 바운스 후 공을 다시 포착한다.
struct BallKalmanTracker: Sendable {
    private let rim: RimCalibration
    private let gravityNormY: Double
    private let maxGateNorm: Double
    private let maxMissedFrames: Int
    private let maxRimZoneMissedFrames: Int
    private let processNoise: Double
    private let measurementNoise: Double

    // 상태 벡터 [x, y, vx, vy]
    private var state: [Double]?
    // 4x4 공분산 행렬 (row-major 16원소)
    private var cov: [Double]?
    private var lastTime: Double?
    private var lastWidthFraction: CGFloat = 0
    private var missedStreak: Int = 0
    private(set) var history: [TrackedBallPoint] = []

    var isActive: Bool { state != nil }

    init(
        rim: RimCalibration,
        heightToWidthRatio: CGFloat,
        maxGateNormalized: Double = 0.08,
        maxMissedFrames: Int = 4,
        maxRimZoneMissedFrames: Int = 24,
        processNoise: Double = 0.002,
        measurementNoise: Double = 0.006
    ) {
        self.rim = rim
        let metersPerNormY = max(Double(rim.metersPerNormalizedY(heightToWidthRatio: heightToWidthRatio)), 1e-4)
        self.gravityNormY = ShotPhysics.gravity / metersPerNormY
        self.maxGateNorm = maxGateNormalized
        self.maxMissedFrames = maxMissedFrames
        self.maxRimZoneMissedFrames = maxRimZoneMissedFrames
        self.processNoise = processNoise
        self.measurementNoise = measurementNoise
    }

    mutating func reset() {
        state = nil
        cov = nil
        lastTime = nil
        lastWidthFraction = 0
        missedStreak = 0
        history.removeAll(keepingCapacity: true)
    }

    private func isNearRim(x: Double, y: Double) -> Bool {
        let halfW = max(Double(rim.widthFraction) * 2.5, 0.08)
        let halfH = max(Double(rim.widthFraction) * 3.2, 0.12)
        return abs(x - Double(rim.center.x)) <= halfW
            && abs(y - Double(rim.center.y)) <= halfH
    }

    @discardableResult
    mutating func update(
        frameIndex: Int,
        time: Double,
        detections: [BallDetection]
    ) -> TrackedBallPoint? {
        guard let currentState = state, let currentCov = cov, let prevTime = lastTime else {
            guard let best = detections.max(by: { $0.confidence < $1.confidence }) else {
                return nil
            }
            state = [Double(best.center.x), Double(best.center.y), 0, 0]
            cov = Self.diagonal([1e-4, 1e-4, 4.0, 4.0])
            lastTime = time
            lastWidthFraction = best.widthFraction
            missedStreak = 0

            let pt = TrackedBallPoint(
                frameIndex: frameIndex,
                time: time,
                point: best.center,
                vx: 0,
                vy: 0,
                widthFraction: best.widthFraction,
                isMeasured: true,
                confidence: best.confidence
            )
            history.append(pt)
            return pt
        }

        let dt = max(time - prevTime, 1e-4)
        let previousMissed = missedStreak
        let (predState, predCov) = predict(state: currentState, cov: currentCov, dt: dt)
        let lastMeasuredNearRim = history.last(where: \.isMeasured).map {
            isNearRim(x: Double($0.point.x), y: Double($0.point.y))
        } ?? false
        let nearRim = isNearRim(x: predState[0], y: predState[1]) || lastMeasuredNearRim

        // 두 번째 프레임은 속도 미확정 상태이므로 게이트를 넓게 허용
        let gate = maxGateNorm * (history.count == 1 ? 2.5 : (1.0 + 0.35 * Double(min(previousMissed, 4))))

        var matched: BallDetection?
        var bestDist = Double.infinity
        for det in detections {
            let d = hypot(Double(det.center.x) - predState[0], Double(det.center.y) - predState[1])
            if d <= gate, d < bestDist {
                bestDist = d
                matched = det
            }
        }

        // 림/백보드/그물 가림 후 재포착: 예측 게이트 밖으로 꺾였더라도 림·그물 재포착 박스 내 공을 우선 연결한다.
        if matched == nil, previousMissed >= 1, nearRim {
            var bestRimDist = Double.infinity
            for det in detections {
                let inReacquireBox = abs(det.center.x - rim.center.x) <= rim.widthFraction * 1.6
                    && det.center.y <= rim.center.y + rim.widthFraction * 2.2
                    && det.center.y >= rim.center.y - rim.widthFraction * 1.8
                guard inReacquireBox else { continue }
                let d = hypot(Double(det.center.x) - predState[0], Double(det.center.y) - predState[1])
                if d < bestRimDist {
                    bestRimDist = d
                    matched = det
                }
            }
        }

        if let matched {
            let r = measurementNoise * measurementNoise
            let s00 = predCov[0] + r
            let s01 = predCov[1]
            let s10 = predCov[4]
            let s11 = predCov[5] + r
            let detS = s00 * s11 - s01 * s10
            guard abs(detS) > 1e-12 else { return nil }

            let invS00 = s11 / detS
            let invS01 = -s01 / detS
            let invS10 = -s10 / detS
            let invS11 = s00 / detS

            var k = [Double](repeating: 0, count: 8)
            for row in 0..<4 {
                let pRow0 = predCov[row * 4 + 0]
                let pRow1 = predCov[row * 4 + 1]
                k[row * 2 + 0] = pRow0 * invS00 + pRow1 * invS10
                k[row * 2 + 1] = pRow0 * invS01 + pRow1 * invS11
            }

            let innovX = Double(matched.center.x) - predState[0]
            let innovY = Double(matched.center.y) - predState[1]

            var newState = predState
            for row in 0..<4 {
                newState[row] += k[row * 2 + 0] * innovX + k[row * 2 + 1] * innovY
            }

            var newCov = predCov
            for row in 0..<4 {
                let k0 = k[row * 2 + 0]
                let k1 = k[row * 2 + 1]
                for col in 0..<4 {
                    newCov[row * 4 + col] = predCov[row * 4 + col]
                        - k0 * predCov[0 * 4 + col]
                        - k1 * predCov[1 * 4 + col]
                }
            }

            // 림 근처에서 2프레임 이상 가려진 뒤 재포착된 경우(충돌/바운스), 실측점 기준으로 속도를 즉시 재추정한다.
            if previousMissed >= 2, isNearRim(x: newState[0], y: newState[1]),
               let lastMeasured = history.last(where: \.isMeasured),
               time - lastMeasured.time > 1e-3 {
                let dtMeasured = time - lastMeasured.time
                newState[0] = Double(matched.center.x)
                newState[1] = Double(matched.center.y)
                newState[2] = Double(matched.center.x - lastMeasured.point.x) / dtMeasured
                newState[3] = Double(matched.center.y - lastMeasured.point.y) / dtMeasured
                newCov[10] = max(newCov[10], 1.2)
                newCov[15] = max(newCov[15], 1.2)
            }

            state = newState
            cov = newCov
            lastTime = time
            lastWidthFraction = lastWidthFraction * 0.7 + matched.widthFraction * 0.3
            missedStreak = 0

            let pt = TrackedBallPoint(
                frameIndex: frameIndex,
                time: time,
                point: NormalizedPoint(x: CGFloat(newState[0]), y: CGFloat(newState[1])),
                vx: CGFloat(newState[2]),
                vy: CGFloat(newState[3]),
                widthFraction: matched.widthFraction,
                isMeasured: true,
                confidence: matched.confidence
            )
            history.append(pt)
            return pt
        }

        // 탐지 누락 시 단기 중력 예측 유지 (림 구간은 백보드/림/그물 가림을 견디도록 길게 유지)
        missedStreak += 1
        let allowedMisses = nearRim ? maxRimZoneMissedFrames : maxMissedFrames
        if missedStreak > allowedMisses {
            state = nil
            cov = nil
            return nil
        }

        state = predState
        cov = predCov
        lastTime = time

        let pt = TrackedBallPoint(
            frameIndex: frameIndex,
            time: time,
            point: NormalizedPoint(x: CGFloat(predState[0]), y: CGFloat(predState[1])),
            vx: CGFloat(predState[2]),
            vy: CGFloat(predState[3]),
            widthFraction: lastWidthFraction,
            isMeasured: false,
            confidence: 0
        )
        history.append(pt)
        return pt
    }

    private func predict(state s: [Double], cov p: [Double], dt: Double) -> ([Double], [Double]) {
        // 림 근처에서 가림이 지속되면 충돌 전 수평 속도를 감쇠해 예측 위치가 백보드 뒤로 날아가지 않도록 한다.
        let vx = (missedStreak >= 1 && isNearRim(x: s[0], y: s[1])) ? s[2] * 0.72 : s[2]
        // Vision 좌표계(y 위로 증가)이므로 중력 항은 음수(-0.5*g*dt^2, -g*dt)
        let predState = [
            s[0] + vx * dt,
            s[1] + s[3] * dt - 0.5 * gravityNormY * dt * dt,
            vx,
            s[3] - gravityNormY * dt
        ]

        let f: [Double] = [
            1, 0, dt, 0,
            0, 1, 0, dt,
            0, 0, 1, 0,
            0, 0, 0, 1
        ]
        let fp = Self.mul4(f, p)
        let ft = Self.transpose4(f)
        var predCov = Self.mul4(fp, ft)

        let qPos = processNoise * dt * dt
        let qVel = processNoise * dt * 4.0
        predCov[0] += qPos
        predCov[5] += qPos
        predCov[10] += qVel
        predCov[15] += qVel
        return (predState, predCov)
    }

    private static func diagonal(_ d: [Double]) -> [Double] {
        var m = [Double](repeating: 0, count: 16)
        for i in 0..<4 { m[i * 4 + i] = d[i] }
        return m
    }

    private static func transpose4(_ a: [Double]) -> [Double] {
        var out = [Double](repeating: 0, count: 16)
        for r in 0..<4 {
            for c in 0..<4 { out[c * 4 + r] = a[r * 4 + c] }
        }
        return out
    }

    private static func mul4(_ a: [Double], _ b: [Double]) -> [Double] {
        var out = [Double](repeating: 0, count: 16)
        for r in 0..<4 {
            for c in 0..<4 {
                var sum = 0.0
                for k in 0..<4 { sum += a[r * 4 + k] * b[k * 4 + c] }
                out[r * 4 + c] = sum
            }
        }
        return out
    }
}
