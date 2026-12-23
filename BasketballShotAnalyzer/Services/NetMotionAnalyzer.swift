import CoreGraphics
import CoreVideo
import Foundation
import ImageIO

/// 림 바로 아래 그물 영역(ROI)의 경량 프레임 차분 에너지를 계산하는 분석기.
///
/// - 자동 림 EMA 미세 흔들림(1~2px)으로 인한 가짜 차분 노이즈를 막기 위해
///   ROI 기준 림(`anchoredRim`)을 고정하고 20×20 고정 격자(400샘플)를 샘플링한다.
/// - 좌표계 변환: 정립(upright) Vision 정규화 좌표(좌하단 원점, y 위로 증가) →
///   원본 `CVPixelBuffer` 픽셀 좌표(좌상단 원점, 회전 방향 `orientation` 반영).
struct NetMotionAnalyzer: Sendable {
    private let gridSize = 20
    private let maxHistory = 600

    private var anchoredRim: RimCalibration?
    private var previousLuma: [UInt8] = []
    private var ringBuffer: [(frameIndex: Int, energy: Double)] = []

    mutating func reset() {
        anchoredRim = nil
        previousLuma.removeAll(keepingCapacity: true)
        ringBuffer.removeAll(keepingCapacity: true)
    }

    @discardableResult
    mutating func update(
        frameIndex: Int,
        pixelBuffer: CVPixelBuffer,
        rim: RimCalibration,
        orientation: CGImagePropertyOrientation = .up
    ) -> Double {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return 0 }

        // 림이 크게 이동한 경우에만 ROI 앵커를 갱신해 미세 EMA 흔들림 노이즈를 제거한다.
        let activeRim: RimCalibration
        if let anchor = anchoredRim {
            let drift = hypot(rim.center.x - anchor.center.x, rim.center.y - anchor.center.y)
            let widthDrift = abs(rim.widthFraction - anchor.widthFraction)
            if drift > rim.widthFraction * 0.20 || widthDrift > anchor.widthFraction * 0.15 {
                anchoredRim = rim
                previousLuma.removeAll(keepingCapacity: true)
                activeRim = rim
            } else {
                activeRim = anchor
            }
        } else {
            anchoredRim = rim
            activeRim = rim
        }

        // 정립 Vision 정규화 좌표계(좌하단 원점) 기준 림 하단 그물 ROI
        let vx0 = max(0.0, Double(activeRim.center.x - activeRim.widthFraction * 0.55))
        let vx1 = min(1.0, Double(activeRim.center.x + activeRim.widthFraction * 0.55))
        let vyTop = max(0.0, min(1.0, Double(activeRim.center.y - activeRim.widthFraction * 0.05)))
        let vyBottom = max(0.0, min(1.0, Double(activeRim.center.y - activeRim.widthFraction * 1.15)))
        guard vx1 > vx0 + 1e-4, vyTop > vyBottom + 1e-4 else { return 0 }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let baseAddr = CVPixelBufferGetBaseAddress(pixelBuffer) else { return 0 }

        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let ptr = baseAddr.assumingMemoryBound(to: UInt8.self)
        let sampleCount = gridSize * gridSize

        var currentLuma = [UInt8]()
        currentLuma.reserveCapacity(sampleCount)

        let denom = Double(max(gridSize - 1, 1))
        for gy in 0..<gridSize {
            let v = Double(gy) / denom
            let vy = vyBottom + (vyTop - vyBottom) * v
            for gx in 0..<gridSize {
                let u = Double(gx) / denom
                let vx = vx0 + (vx1 - vx0) * u

                let (bx, by) = Self.rawBufferPoint(visionX: vx, visionY: vy, orientation: orientation)
                let px = min(max(Int((bx * Double(width - 1)).rounded()), 0), width - 1)
                let py = min(max(Int((by * Double(height - 1)).rounded()), 0), height - 1)
                let offset = py * bytesPerRow + px * 4

                // BGRA32 근사 휘도: (B + 2*G + R) >> 2
                let b = Int(ptr[offset])
                let g = Int(ptr[offset + 1])
                let r = Int(ptr[offset + 2])
                currentLuma.append(UInt8((b + (g << 1) + r) >> 2))
            }
        }

        let energy: Double
        if previousLuma.count == currentLuma.count, !currentLuma.isEmpty {
            var diffSum = 0
            for i in 0..<currentLuma.count {
                diffSum += abs(Int(currentLuma[i]) - Int(previousLuma[i]))
            }
            energy = Double(diffSum) / Double(currentLuma.count)
        } else {
            energy = 0
        }

        previousLuma = currentLuma

        ringBuffer.append((frameIndex: frameIndex, energy: energy))
        if ringBuffer.count > maxHistory {
            ringBuffer.removeFirst(ringBuffer.count - maxHistory)
        }
        return energy
    }

    /// 림 통과 직전 정적 배경 대비 통과 직후 그물 ROI 에너지 급증 배수를 계산한다.
    /// - Parameter baselineBeforeFrame: 다중 바운스(림 맞고 골) 시 첫 접촉 이전의 정적 배경 프레임을 지정한다.
    func motionRatioAround(
        crossingFrame: Int,
        baselineBeforeFrame: Int? = nil,
        preWindow: Int = 14,
        postWindow: Int = 14
    ) -> Double? {
        let preAnchor = min(baselineBeforeFrame ?? crossingFrame, crossingFrame)
        let preVals = ringBuffer
            .filter { $0.frameIndex >= preAnchor - preWindow && $0.frameIndex < preAnchor - 2 }
            .map(\.energy)
            .sorted()
        let postVals = ringBuffer
            .filter { $0.frameIndex >= crossingFrame && $0.frameIndex <= crossingFrame + postWindow }
            .map(\.energy)

        guard let peakPost = postVals.max() else { return nil }
        let baselineMedian = preVals.isEmpty ? 1.0 : preVals[preVals.count / 2]
        let baseline = max(baselineMedian, 0.5)
        return peakPost / baseline
    }

    /// 정립 Vision 좌표(좌하단 원점)를 원본 `CVPixelBuffer` 정규화 좌표(좌상단 원점)로 변환한다.
    static func rawBufferPoint(
        visionX vx: Double,
        visionY vy: Double,
        orientation: CGImagePropertyOrientation
    ) -> (x: Double, y: Double) {
        switch orientation {
        case .up:
            return (vx, 1.0 - vy)
        case .upMirrored:
            return (1.0 - vx, 1.0 - vy)
        case .down:
            return (1.0 - vx, vy)
        case .downMirrored:
            return (vx, vy)
        case .right:
            return (1.0 - vy, 1.0 - vx)
        case .rightMirrored:
            return (vy, 1.0 - vx)
        case .left:
            return (vy, vx)
        case .leftMirrored:
            return (1.0 - vy, vx)
        }
    }
}
