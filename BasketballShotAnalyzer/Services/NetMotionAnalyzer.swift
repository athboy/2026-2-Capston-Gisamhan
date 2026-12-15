import CoreGraphics
import CoreVideo
import Foundation

/// 림 바로 아래 그물 영역(ROI)의 경량 프레임 차분 에너지를 계산하는 분석기.
///
/// - 60fps 실시간 부하를 최소화하기 위해 BGRA32 픽셀 버퍼의 그물 ROI만 2px 간격으로 샘플링한다.
/// - 좌표계 변환: Vision 정규화 좌표(좌하단 원점, y 위로 증가) → `CVPixelBuffer` 픽셀 좌표(좌상단 원점, y 아래로 증가).
struct NetMotionAnalyzer: Sendable {
    private var previousLuma: [UInt8] = []
    private var previousCount: Int = 0
    private var ringBuffer: [(frameIndex: Int, energy: Double)] = []
    private let maxHistory = 90

    mutating func reset() {
        previousLuma.removeAll(keepingCapacity: true)
        previousCount = 0
        ringBuffer.removeAll(keepingCapacity: true)
    }

    @discardableResult
    mutating func update(
        frameIndex: Int,
        pixelBuffer: CVPixelBuffer,
        rim: RimCalibration
    ) -> Double {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return 0 }

        // Vision(좌하단) → CVPixelBuffer(좌상단) 변환
        let rimCxPx = Double(rim.center.x) * Double(width)
        let rimCyPx = (1.0 - Double(rim.center.y)) * Double(height)
        let rimWidthPx = Double(rim.widthFraction) * Double(width)

        let x0 = max(0, Int((rimCxPx - rimWidthPx * 0.65).rounded()))
        let x1 = min(width, Int((rimCxPx + rimWidthPx * 0.65).rounded()))
        let y0 = max(0, Int((rimCyPx + rimWidthPx * 0.05).rounded()))
        let y1 = min(height, Int((rimCyPx + rimWidthPx * 1.15).rounded()))
        guard x1 > x0 + 2, y1 > y0 + 2 else { return 0 }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let baseAddr = CVPixelBufferGetBaseAddress(pixelBuffer) else { return 0 }

        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let ptr = baseAddr.assumingMemoryBound(to: UInt8.self)

        let cols = (x1 - x0 + 1) / 2
        let rows = (y1 - y0 + 1) / 2
        let sampleCount = cols * rows
        guard sampleCount > 0 else { return 0 }

        var currentLuma = [UInt8]()
        currentLuma.reserveCapacity(sampleCount)

        var y = y0
        while y < y1 {
            let rowPtr = ptr.advanced(by: y * bytesPerRow)
            var x = x0
            while x < x1 {
                let offset = x * 4
                // BGRA32 근사 휘도: (B + 2*G + R) >> 2
                let b = Int(rowPtr[offset])
                let g = Int(rowPtr[offset + 1])
                let r = Int(rowPtr[offset + 2])
                currentLuma.append(UInt8((b + (g << 1) + r) >> 2))
                x += 2
            }
            y += 2
        }

        let energy: Double
        if previousCount == currentLuma.count, previousCount > 0 {
            var diffSum = 0
            for i in 0..<currentLuma.count {
                diffSum += abs(Int(currentLuma[i]) - Int(previousLuma[i]))
            }
            energy = Double(diffSum) / Double(currentLuma.count)
        } else {
            energy = 0
        }

        previousLuma = currentLuma
        previousCount = currentLuma.count

        ringBuffer.append((frameIndex: frameIndex, energy: energy))
        if ringBuffer.count > maxHistory {
            ringBuffer.removeFirst(ringBuffer.count - maxHistory)
        }
        return energy
    }

    /// 림 통과 직전 정적 배경 대비 통과 직후 그물 ROI 에너지 급증 배수를 계산한다.
    func motionRatioAround(crossingFrame: Int, preWindow: Int = 12, postWindow: Int = 10) -> Double? {
        let preVals = ringBuffer
            .filter { $0.frameIndex >= crossingFrame - preWindow && $0.frameIndex < crossingFrame - 2 }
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
}
