import CoreGraphics
import Foundation

/// 측면 촬영(80~90°) 깊이 모호성을 해결하기 위한 하이브리드 골/노골 판정 설정.
struct HybridGoalConfig: Equatable, Sendable {
    /// 림 반지름 대비 내경 허용 비율 (백아이언·림인 슛 허용)
    var innerRimRatio: CGFloat = 0.92
    /// 공 지름(24cm) / 림 지름(45cm) ≈ 0.533 기준 원근 크기 허용 범위
    var minBallToRimRatio: CGFloat = 0.34
    var maxBallToRimRatio: CGFloat = 0.80
    /// 림 통과 후 그물 구간 내 수평 속도(|vx|)가 초기 진입 속도 대비 이 비율 이하로 떨어지면 그물 감속 인정
    var maxPostVxRatioForBraking: Double = 0.78
    /// 림 하단 ROI 그물 흔들림 에너지가 정적 배경 대비 이 배수 이상이면 그물 반응 인정
    var minNetMotionRatio: Double = 1.65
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
    let throughNetConfirmed: Bool
    let ballToRimRatio: CGFloat?
    let perspectiveSizeOK: Bool
    let postVxRatio: Double?
    let netBrakingDetected: Bool
    let netMotionRatio: Double?
    let netMotionDetected: Bool
    let mlMadeProbability: Double?

    /// 테스트·디버깅용 한 줄 판정 근거 요약.
    var debugSummary: String {
        let aiSuffix = mlMadeProbability.map { " · AI(\(Int(($0 * 100).rounded()))%)" } ?? ""
        guard rimCrossingOK else {
            return "림통과✗ (림 내경 밖 통과)\(aiSuffix)"
        }
        guard !bouncedOut else {
            return "림통과✓ · 림튕김✗ (그물 진입 전 반전/이탈)\(aiSuffix)"
        }
        let ratioText = ballToRimRatio.map { String(format: "(%.2f)", Double($0)) } ?? ""
        let vxText = postVxRatio.map { String(format: "(%.2f)", $0) } ?? ""
        let motionText = netMotionRatio.map { String(format: "(%.1fx)", $0) } ?? ""
        return "통과✓ · 관통\(throughNetConfirmed ? "✓" : "✗") · 크기\(ratioText)\(perspectiveSizeOK ? "✓" : "✗") · 감속\(vxText)\(netBrakingDetected ? "✓" : "✗") · 그물\(motionText)\(netMotionDetected ? "✓" : "✗")\(aiSuffix) (\(String(format: "%.2f", score)))"
    }
}

/// 다중 하강 통과(림 맞고 골) + 실측점 우선 보간(뱅크샷 가림 보정) + 5대 물리·시각 단서 + 선택적 2차 AI 융합 골 판정기.
///
/// - 좌표계: Vision 정규화 좌표(0~1, 좌하단 원점, y 위로 증가).
/// - 바닥 바운스 오판을 막기 위해 각 통과 후보의 검사는 그물 구간(`rim.center.y - 1.50 * rimWidth`)까지만 수행한다.
enum HybridGoalClassifier {
    private struct CrossingCandidate {
        let trackIndex: Int
        let crossingFrame: Int
        let crossingTime: Double
        let crossX: CGFloat
    }

    /// 그물 모션의 정적 배경 기준 프레임(첫 림 접근 직전)을 찾는다.
    static func firstRimApproachFrame(in track: [TrackedBallPoint], rim: RimCalibration) -> Int? {
        if let firstNear = track.first(where: {
            abs($0.point.x - rim.center.x) <= rim.widthFraction * 1.5
                && abs($0.point.y - rim.center.y) <= rim.widthFraction * 1.5
        }) {
            return firstNear.frameIndex
        }
        for i in 1..<track.count {
            if track[i - 1].point.y >= rim.center.y, track[i].point.y < rim.center.y {
                return track[i].frameIndex
            }
        }
        return nil
    }

    static func classify(
        track: [TrackedBallPoint],
        rim: RimCalibration,
        netMotionRatio: Double? = nil,
        mlMadeProbability: Double? = nil,
        config: HybridGoalConfig = .init()
    ) -> HybridGoalDecision {
        let halfRim = rim.widthFraction * 0.5
        guard track.count >= 4, halfRim > 0 else {
            return emptyDecision(netMotionRatio: netMotionRatio, mlMadeProbability: mlMadeProbability, bouncedOut: false)
        }

        let candidates = extractCrossingCandidates(track: track, rim: rim)
        guard !candidates.isEmpty else {
            return emptyDecision(netMotionRatio: netMotionRatio, mlMadeProbability: mlMadeProbability, bouncedOut: true)
        }

        // 첫 접촉 이전의 초기 수평 진입 속도 (림 맞고 수직 낙하한 2차 통과에서도 감속을 정확히 평가하기 위함)
        let firstIdx = candidates[0].trackIndex
        let initialApproachVx = horizontalSpeed(of: Array(track[max(0, firstIdx - 6)..<firstIdx])) ?? 0

        var bestDecision: HybridGoalDecision?
        for cand in candidates {
            let decision = evaluateCandidate(
                cand,
                in: track,
                rim: rim,
                initialApproachVx: initialApproachVx,
                netMotionRatio: netMotionRatio,
                mlMadeProbability: mlMadeProbability,
                config: config
            )
            if let currentBest = bestDecision {
                if decision.score > currentBest.score + 1e-6 || abs(decision.score - currentBest.score) <= 1e-6 {
                    bestDecision = decision
                }
            } else {
                bestDecision = decision
            }
        }

        return bestDecision ?? emptyDecision(
            netMotionRatio: netMotionRatio,
            mlMadeProbability: mlMadeProbability,
            bouncedOut: true
        )
    }

    // MARK: - Helpers

    private static func extractCrossingCandidates(
        track: [TrackedBallPoint],
        rim: RimCalibration
    ) -> [CrossingCandidate] {
        var candidates: [CrossingCandidate] = []

        // 1) 실측점(isMeasured) 쌍 우선 탐색: 뱅크샷·림 가림 중 Kalman 수평 관성 오버슈트 제거
        let measuredIndexed = track.enumerated().filter { $0.element.isMeasured }
        if measuredIndexed.count >= 2 {
            for k in 1..<measuredIndexed.count {
                let prev = measuredIndexed[k - 1]
                let curr = measuredIndexed[k]
                let dt = curr.element.time - prev.element.time
                if prev.element.point.y >= rim.center.y,
                   curr.element.point.y < rim.center.y,
                   dt <= 0.50 {
                    let denom = max(prev.element.point.y - curr.element.point.y, 1e-6)
                    let t = (prev.element.point.y - rim.center.y) / denom
                    let crossX = prev.element.point.x + (curr.element.point.x - prev.element.point.x) * t
                    candidates.append(
                        CrossingCandidate(
                            trackIndex: curr.offset,
                            crossingFrame: curr.element.frameIndex,
                            crossingTime: curr.element.time,
                            crossX: crossX
                        )
                    )
                }
            }
        }

        // 2) 전체 트랙 보완 탐색 (실측점 쌍이 없는 구간의 하강 통과 추가)
        for i in 1..<track.count {
            let p0 = track[i - 1].point
            let p1 = track[i].point
            if p0.y >= rim.center.y, p1.y < rim.center.y {
                let time = track[i].time
                let duplicate = candidates.contains { abs($0.crossingTime - time) <= 0.14 }
                if !duplicate {
                    let denom = max(p0.y - p1.y, 1e-6)
                    let t = (p0.y - rim.center.y) / denom
                    let crossX = p0.x + (p1.x - p0.x) * t
                    candidates.append(
                        CrossingCandidate(
                            trackIndex: i,
                            crossingFrame: track[i].frameIndex,
                            crossingTime: time,
                            crossX: crossX
                        )
                    )
                }
            }
        }

        return candidates.sorted { $0.crossingTime < $1.crossingTime }
    }

    private static func evaluateCandidate(
        _ cand: CrossingCandidate,
        in track: [TrackedBallPoint],
        rim: RimCalibration,
        initialApproachVx: Double,
        netMotionRatio: Double?,
        mlMadeProbability: Double?,
        config: HybridGoalConfig
    ) -> HybridGoalDecision {
        let halfRim = rim.widthFraction * 0.5
        let idx = cand.trackIndex
        let crossX = cand.crossX

        // 그물 구간까지만 절단 (바닥 바운스 및 이후 2차 바운스 구간 분리)
        let netBottomY = rim.center.y - rim.widthFraction * 1.50
        var netZonePoints: [TrackedBallPoint] = []
        for i in idx..<track.count {
            let pt = track[i]
            if pt.time - cand.crossingTime > 0.40 { break }
            netZonePoints.append(pt)
            if pt.point.y < netBottomY { break }
            if i > idx, pt.point.y > rim.center.y + rim.widthFraction * 0.15 { break }
        }

        // 실측 공이 림 바로 아래 그물 원통 내부로 하강 출현했는지 확인 (뱅크샷·림인 핵심 단서)
        let netCylinderUpperY = rim.center.y - rim.widthFraction * 0.18
        let netCylinderHalfWidth = max(rim.widthFraction * 0.65, halfRim + 0.006)
        let hasMeasuredNetCylinderPoint = netZonePoints.contains { pt in
            pt.isMeasured
                && pt.point.y <= netCylinderUpperY
                && pt.point.y >= rim.center.y - rim.widthFraction * 1.55
                && abs(pt.point.x - rim.center.x) <= netCylinderHalfWidth
        }

        // 원거리 작은 림 여유치(+0.005) + 그물 내 실측 출현 시 백보드 뱅크샷 허용 폭 적용
        let standardTol = halfRim * config.innerRimRatio + 0.005
        let bankTol = halfRim * 1.38 + 0.008
        let allowedTol = hasMeasuredNetCylinderPoint ? max(standardTol, bankTol) : standardTol
        let rimCrossingOK = abs(crossX - rim.center.x) <= allowedTol

        // 그물 상단 구간 내에서 위로 튀어 오르거나 바깥으로 멀어지며 이탈하면 림 튕김
        var bouncedOut = false
        for i in 1..<netZonePoints.count {
            let prev = netZonePoints[i - 1].point
            let curr = netZonePoints[i].point
            let stillInUpperNet = prev.y > rim.center.y - rim.widthFraction * 0.90
            if stillInUpperNet {
                if curr.y > prev.y + rim.widthFraction * 0.12 {
                    bouncedOut = true
                    break
                }
                let currDistX = abs(curr.x - rim.center.x)
                let prevDistX = abs(prev.x - rim.center.x)
                if currDistX > rim.widthFraction * 0.92, currDistX >= prevDistX {
                    bouncedOut = true
                    break
                }
            }
        }

        guard rimCrossingOK, !bouncedOut else {
            let fallbackScore: Double
            if let pML = mlMadeProbability {
                fallbackScore = min(max(0.68 * pML + 0.32 * 0.05, 0), 1)
            } else {
                fallbackScore = 0.05
            }
            return HybridGoalDecision(
                made: fallbackScore >= config.decisionThreshold,
                score: fallbackScore,
                crossingFrame: cand.crossingFrame,
                crossingX: crossX,
                rimCrossingOK: rimCrossingOK,
                bouncedOut: bouncedOut,
                throughNetConfirmed: false,
                ballToRimRatio: nil,
                perspectiveSizeOK: false,
                postVxRatio: nil,
                netBrakingDetected: false,
                netMotionRatio: netMotionRatio,
                netMotionDetected: false,
                mlMadeProbability: mlMadeProbability
            )
        }

        // 그물 중심 관통 단서
        let reachedBelowNetTop = (netZonePoints.last?.point.y ?? rim.center.y) < rim.center.y - rim.widthFraction * 0.30
        let hasPointInNetCylinder = netZonePoints.contains { pt in
            pt.point.y <= netCylinderUpperY
                && pt.point.y >= netBottomY
                && abs(pt.point.x - rim.center.x) <= netCylinderHalfWidth
        }
        let throughNetConfirmed = reachedBelowNetTop && hasPointInNetCylinder

        // 원근 크기 비율 검증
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

        // 그물 구간 수평 속도 감속 검증 (림 맞고 수직 낙하한 경우 초기 진입 속도 대비로 평가)
        let localPreVx = horizontalSpeed(of: Array(track[max(0, idx - 5)..<idx])) ?? 0
        let referencePreVx = max(localPreVx, initialApproachVx)
        let postVx = horizontalSpeed(of: netZonePoints)
        var postVxRatio: Double? = nil
        var netBrakingDetected = false
        if let postVx, referencePreVx > 1e-4 {
            let ratio = postVx / referencePreVx
            postVxRatio = ratio
            netBrakingDetected = ratio <= config.maxPostVxRatioForBraking
        }

        // 림 하단 ROI 그물 흔들림 검증
        let netMotionDetected = (netMotionRatio ?? 0) >= config.minNetMotionRatio

        var physicsScore = 0.22
        physicsScore += perspectiveSizeOK ? 0.15 : -0.30
        if throughNetConfirmed { physicsScore += 0.15 }
        if netBrakingDetected { physicsScore += 0.25 }
        if netMotionDetected { physicsScore += 0.25 }
        physicsScore = min(max(physicsScore, 0), 1)

        let finalScore: Double
        if let pML = mlMadeProbability {
            finalScore = min(max(0.68 * pML + 0.32 * physicsScore, 0), 1)
        } else {
            finalScore = physicsScore
        }

        return HybridGoalDecision(
            made: finalScore >= config.decisionThreshold,
            score: finalScore,
            crossingFrame: cand.crossingFrame,
            crossingX: crossX,
            rimCrossingOK: rimCrossingOK,
            bouncedOut: bouncedOut,
            throughNetConfirmed: throughNetConfirmed,
            ballToRimRatio: ballToRimRatio,
            perspectiveSizeOK: perspectiveSizeOK,
            postVxRatio: postVxRatio,
            netBrakingDetected: netBrakingDetected,
            netMotionRatio: netMotionRatio,
            netMotionDetected: netMotionDetected,
            mlMadeProbability: mlMadeProbability
        )
    }

    private static func horizontalSpeed(of points: [TrackedBallPoint]) -> Double? {
        guard points.count >= 2 else { return nil }
        let dt = points.last!.time - points.first!.time
        guard dt > 1e-4 else { return nil }
        return abs(Double(points.last!.point.x - points.first!.point.x) / dt)
    }

    private static func emptyDecision(
        netMotionRatio: Double?,
        mlMadeProbability: Double?,
        bouncedOut: Bool
    ) -> HybridGoalDecision {
        HybridGoalDecision(
            made: false,
            score: 0,
            crossingFrame: nil,
            crossingX: nil,
            rimCrossingOK: false,
            bouncedOut: bouncedOut,
            throughNetConfirmed: false,
            ballToRimRatio: nil,
            perspectiveSizeOK: false,
            postVxRatio: nil,
            netBrakingDetected: false,
            netMotionRatio: netMotionRatio,
            netMotionDetected: false,
            mlMadeProbability: mlMadeProbability
        )
    }
}
