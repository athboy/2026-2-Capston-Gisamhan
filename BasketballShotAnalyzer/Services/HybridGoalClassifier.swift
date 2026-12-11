import CoreGraphics
import Foundation

/// 측면 촬영(80~90°) 깊이 모호성을 해결하기 위한 하이브리드 골/노골 판정 설정.
struct HybridGoalConfig: Equatable, Sendable {
    /// 림 반지름 대비 내경 허용 비율
    var innerRimRatio: CGFloat = 0.78
    /// 공 지름(24cm) / 림 지름(45cm) ≈ 0.533 기준 원근 크기 허용 범위
    var minBallToRimRatio: CGFloat = 0.38
    var maxBallToRimRatio: CGFloat = 0.72
    /// 림 통과 후 수평 속도(|vx|)가 통과 전의 이 비율 이하로 떨어지면 그물 감속 인정
    var maxPostVxRatioForBraking: Double = 0.72
    /// 림 하단 ROI 그물 흔들림 에너지가 정적 배경 대비 이 배수 이상이면 그물 반응 인정
    var minNetMotionRatio: Double = 1.8
    /// 최종 골 확정 임계 점수 (0~1)
    var decisionThreshold: Double = 0.55
}

/// 하이브리드 골 판정 결과 및 단서별 근거.
struct HybridGoalDecision: Equatable, Sendable {
    let made: Bool
    let score: Double
    let crossingFrame: Int?
    let crossingX: CGFloat?
    let rimCrossingOK: Bool
    let bouncedOut: Bool
    let ballToRimRatio: CGFloat?
    let perspectiveSizeOK: Bool
    let postVxRatio: Double?
    let netBrakingDetected: Bool
    let netMotionRatio: Double?
    let netMotionDetected: Bool
}

/// 4가지 물리·시각 단서를 결합해 측면 촬영에서도 림 앞/뒤 에어볼을 구분하는 골 판정기.
///
/// 좌표계: Vision 정규화 좌표(0~1, 좌하단 원점, y 위로 증가).
enum HybridGoalClassifier {
    static func classify(
        track: [TrackedBallPoint],
        rim: RimCalibration,
        netMotionRatio: Double? = nil,
        config: HybridGoalConfig = .init()
    ) -> HybridGoalDecision {
        let halfRim = rim.widthFraction * 0.5
        guard track.count >= 4, halfRim > 0 else {
            return HybridGoalDecision(
                made: false,
                score: 0,
                crossingFrame: nil,
                crossingX: nil,
                rimCrossingOK: false,
                bouncedOut: false,
                ballToRimRatio: nil,
                perspectiveSizeOK: false,
                postVxRatio: nil,
                netBrakingDetected: false,
                netMotionRatio: netMotionRatio,
                netMotionDetected: false
            )
        }

        // 1) Vision 좌표계(y 위로 증가)에서 림 높이(rim.center.y)를 위→아래로 통과한 지점 탐색
        var crossingIndex: Int?
        var crossingX: CGFloat?
        for i in 1..<track.count {
            let p0 = track[i - 1].point
            let p1 = track[i].point
            if p0.y >= rim.center.y, p1.y < rim.center.y {
                let denom = max(p0.y - p1.y, 1e-6)
                let t = (p0.y - rim.center.y) / denom
                crossingX = p0.x + (p1.x - p0.x) * t
                crossingIndex = i
                break
            }
        }

        guard let idx = crossingIndex, let crossX = crossingX else {
            return HybridGoalDecision(
                made: false,
                score: 0,
                crossingFrame: nil,
                crossingX: nil,
                rimCrossingOK: false,
                bouncedOut: true,
                ballToRimRatio: nil,
                perspectiveSizeOK: false,
                postVxRatio: nil,
                netBrakingDetected: false,
                netMotionRatio: netMotionRatio,
                netMotionDetected: false
            )
        }

        let crossingFrame = track[idx].frameIndex
        let rimCrossingOK = abs(crossX - rim.center.x) <= halfRim * config.innerRimRatio

        // 통과 이후 위로 튀어 오르거나(y 증가) 림 폭 밖으로 벗어나면 림 튕김(노골)
        let after = Array(track[idx...])
        var bouncedOut = false
        for i in 1..<after.count {
            if after[i].point.y > after[i - 1].point.y + rim.widthFraction * 0.12 {
                bouncedOut = true
                break
            }
            if abs(after[i].point.x - rim.center.x) > rim.widthFraction * 0.95 {
                bouncedOut = true
                break
            }
        }

        guard rimCrossingOK, !bouncedOut else {
            return HybridGoalDecision(
                made: false,
                score: 0.05,
                crossingFrame: crossingFrame,
                crossingX: crossX,
                rimCrossingOK: rimCrossingOK,
                bouncedOut: bouncedOut,
                ballToRimRatio: nil,
                perspectiveSizeOK: false,
                postVxRatio: nil,
                netBrakingDetected: false,
                netMotionRatio: netMotionRatio,
                netMotionDetected: false
            )
        }

        // 2) 원근 크기 비율 검증 (공 가로폭 / 림 가로폭 ≈ 0.533)
        let nearStart = max(0, idx - 4)
        let nearEnd = min(track.count, idx + 3)
        let widths = track[nearStart..<nearEnd]
            .filter { $0.isMeasured && $0.widthFraction > 0 }
            .map(\.widthFraction)
            .sorted()

        var ballToRimRatio: CGFloat? = nil
        var perspectiveSizeOK = true
        if !widths.isEmpty {
            let medianWidth = widths[widths.count / 2]
            let ratio = medianWidth / rim.widthFraction
            ballToRimRatio = ratio
            perspectiveSizeOK = ratio >= config.minBallToRimRatio && ratio <= config.maxBallToRimRatio
        }

        // 3) 그물 통과 수평 속도 감속 검증
        let preSlice = Array(track[max(0, idx - 4)..<idx])
        let postSlice = Array(track[idx..<min(track.count, idx + 5)])
        var postVxRatio: Double? = nil
        var netBrakingDetected = false
        if preSlice.count >= 2, postSlice.count >= 2 {
            let preDt = max(preSlice.last!.time - preSlice.first!.time, 1e-4)
            let postDt = max(postSlice.last!.time - postSlice.first!.time, 1e-4)
            let preVx = abs(Double(preSlice.last!.point.x - preSlice.first!.point.x) / preDt)
            let postVx = abs(Double(postSlice.last!.point.x - postSlice.first!.point.x) / postDt)
            if preVx > 1e-4 {
                let ratio = postVx / preVx
                postVxRatio = ratio
                netBrakingDetected = ratio <= config.maxPostVxRatioForBraking
            }
        }

        // 4) 림 하단 ROI 그물 흔들림 검증
        let netMotionDetected = (netMotionRatio ?? 0) >= config.minNetMotionRatio

        var score = 0.30
        score += perspectiveSizeOK ? 0.20 : -0.30
        if netBrakingDetected { score += 0.25 }
        if netMotionDetected { score += 0.25 }
        score = min(max(score, 0), 1)

        return HybridGoalDecision(
            made: score >= config.decisionThreshold,
            score: score,
            crossingFrame: crossingFrame,
            crossingX: crossX,
            rimCrossingOK: rimCrossingOK,
            bouncedOut: bouncedOut,
            ballToRimRatio: ballToRimRatio,
            perspectiveSizeOK: perspectiveSizeOK,
            postVxRatio: postVxRatio,
            netBrakingDetected: netBrakingDetected,
            netMotionRatio: netMotionRatio,
            netMotionDetected: netMotionDetected
        )
    }
}
