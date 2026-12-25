import CoreGraphics
import CoreML
import CoreVideo
import Foundation
import ImageIO
import Vision

/// 2차 골/노골 전용 Rim-ROI 시공간 분류기(`Arc45GoalClassifier.mlpackage` → `.mlmodelc`) 서비스.
///
/// - Python `ml/goal_classifier/roi_tile_spec.py`와 100% 동일한 규격(4×4 타일, 96×96 → 384×384 RGB)을 사용한다.
/// - 번들에 `Arc45GoalClassifier.mlmodelc`가 아직 없으면 `isAvailable == false`로 동작하며
///   프레임 버퍼링·추론 부하가 전혀 발생하지 않는다.
final class RimGoalClassifierService: @unchecked Sendable {
    static let tileSize = 96
    static let gridSize = 4
    static let imageSize = 384
    static let timeOffsets: [Double] = [
        -0.20, -0.12, -0.06, 0.00,
         0.05,  0.10,  0.16, 0.22,
         0.30,  0.38,  0.48, 0.58,
         0.68,  0.78,  0.88, 1.00
    ]

    private struct TimedPatch {
        let time: Double
        /// 96×96 RGBA8 픽셀 바이트 (96 * 96 * 4 = 36,864 bytes)
        let rgba: [UInt8]
    }

    private let request: VNCoreMLRequest?
    private let lock = NSLock()
    private var patches: [TimedPatch] = []
    private let maxPatches = 160

    var isAvailable: Bool { request != nil }

    init() {
        self.request = Self.loadRequest()
    }

    func resetBuffer() {
        lock.lock()
        patches.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    /// 림 주변 정사각형 ROI를 96×96 RGBA 패치로 크롭해 링 버퍼에 기록한다.
    /// (모델이 번들에 없으면 즉시 반환해 CPU 오버헤드 0)
    func recordFrame(
        time: Double,
        pixelBuffer: CVPixelBuffer,
        rim: RimCalibration,
        heightToWidthRatio: CGFloat,
        orientation: CGImagePropertyOrientation
    ) {
        guard isAvailable else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return }

        // Vision 정립 좌표계(좌하단 원점): Python roi_tile_spec.py의 픽셀 정사각형 크롭과 1:1 일치
        // 가로: rimCx ± 1.60 * rwX, 세로: rwY = rwX / heightToWidthRatio 적용해 픽셀 종횡비 보정
        let rwX = Double(rim.widthFraction)
        let rwY = rwX / max(Double(heightToWidthRatio), 0.1)
        let vx0 = Double(rim.center.x) - rwX * 1.60
        let vx1 = Double(rim.center.x) + rwX * 1.60
        let vyBottom = Double(rim.center.y) - rwY * 1.90
        let vyTop = Double(rim.center.y) + rwY * 1.30

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let baseAddr = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }

        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let ptr = baseAddr.assumingMemoryBound(to: UInt8.self)

        let ts = Self.tileSize
        var rgba = [UInt8](repeating: 255, count: ts * ts * 4)
        let denom = Double(ts - 1)

        // 타일 내부 y=0이 상단(vyTop), y=ts-1이 하단(vyBottom)이 되도록 정립 크롭
        for ty in 0..<ts {
            let vy = vyTop - (vyTop - vyBottom) * (Double(ty) / denom)
            let clampedVy = min(max(vy, 0.0), 1.0)
            for tx in 0..<ts {
                let vx = vx0 + (vx1 - vx0) * (Double(tx) / denom)
                let clampedVx = min(max(vx, 0.0), 1.0)

                let (bx, by) = NetMotionAnalyzer.rawBufferPoint(
                    visionX: clampedVx,
                    visionY: clampedVy,
                    orientation: orientation
                )
                let px = min(max(Int((bx * Double(width - 1)).rounded()), 0), width - 1)
                let py = min(max(Int((by * Double(height - 1)).rounded()), 0), height - 1)
                let srcOff = py * bytesPerRow + px * 4
                let dstOff = (ty * ts + tx) * 4

                // BGRA32 → RGBA8
                rgba[dstOff + 0] = ptr[srcOff + 2]
                rgba[dstOff + 1] = ptr[srcOff + 1]
                rgba[dstOff + 2] = ptr[srcOff + 0]
                rgba[dstOff + 3] = 255
            }
        }

        lock.lock()
        patches.append(TimedPatch(time: time, rgba: rgba))
        if patches.count > maxPatches {
            patches.removeFirst(patches.count - maxPatches)
        }
        lock.unlock()
    }

    /// 첫 림 접근 시각(`anchorTime`) 기준으로 16개 시점의 4×4(384×384) 몽타주를 생성해 `P(made)`를 추론한다.
    func predictMadeProbability(anchorTime: Double) -> Double? {
        guard let request else { return nil }

        lock.lock()
        let snapshot = patches
        lock.unlock()
        guard !snapshot.isEmpty else { return nil }

        guard let montageImage = buildMontageCGImage(from: snapshot, anchorTime: anchorTime) else {
            return nil
        }

        let handler = VNImageRequestHandler(cgImage: montageImage, orientation: .up)
        guard (try? handler.perform([request])) != nil else { return nil }

        // 1) Core ML Classifier 메타데이터가 포함된 경우 ("made" / "0" / "class_0" 및 "miss" 폴백 지원)
        if let classifications = request.results as? [VNClassificationObservation], !classifications.isEmpty {
            if let madeObs = classifications.first(where: {
                let id = $0.identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return id == "made" || id == "0" || id == "class_0"
            }) {
                return Double(madeObs.confidence)
            }
            if let missObs = classifications.first(where: {
                let id = $0.identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return id == "miss" || id == "1" || id == "class_1"
            }) {
                return max(0.0, min(1.0, 1.0 - Double(missObs.confidence)))
            }
        }

        // 2) Dictionary 또는 Raw MLMultiArray 출력인 경우 (ImageFolder 알파벳 순: 0 = made, 1 = miss)
        if let feature = (request.results as? [VNCoreMLFeatureValueObservation])?.first {
            let dict = feature.featureValue.dictionaryValue
            if !dict.isEmpty {
                if let val = (dict["made"] ?? dict["0"] ?? dict[NSNumber(value: 0)])?.doubleValue {
                    return max(0.0, min(1.0, val))
                }
                if let missVal = (dict["miss"] ?? dict["1"] ?? dict[NSNumber(value: 1)])?.doubleValue {
                    return max(0.0, min(1.0, 1.0 - missVal))
                }
            }
            if let array = feature.featureValue.multiArrayValue, array.count >= 2 {
                let v0 = array[0].doubleValue
                let v1 = array[1].doubleValue
                let sum = v0 + v1
                if v0 >= 0, v1 >= 0, abs(sum - 1.0) < 0.05 {
                    return max(0.0, min(1.0, v0))
                }
                // Logits인 경우 Softmax 적용
                let maxV = max(v0, v1)
                let e0 = exp(v0 - maxV)
                let e1 = exp(v1 - maxV)
                return e0 / (e0 + e1)
            }
        }

        return nil
    }

    private func buildMontageCGImage(from snapshot: [TimedPatch], anchorTime: Double) -> CGImage? {
        let ts = Self.tileSize
        let gs = Self.gridSize
        let imgSize = Self.imageSize
        var canvas = [UInt8](repeating: 0, count: imgSize * imgSize * 4)

        for (idx, offset) in Self.timeOffsets.enumerated() {
            let targetTime = anchorTime + offset
            guard let nearest = snapshot.min(by: { abs($0.time - targetTime) < abs($1.time - targetTime) }) else {
                continue
            }
            let row = idx / gs
            let col = idx % gs
            let dstOriginY = row * ts
            let dstOriginX = col * ts

            for y in 0..<ts {
                let srcRowStart = y * ts * 4
                let dstRowStart = ((dstOriginY + y) * imgSize + dstOriginX) * 4
                for byteIdx in 0..<(ts * 4) {
                    canvas[dstRowStart + byteIdx] = nearest.rgba[srcRowStart + byteIdx]
                }
            }
        }

        let data = Data(canvas)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: imgSize,
            height: imgSize,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: imgSize * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func loadRequest() -> VNCoreMLRequest? {
        guard let url = Bundle.main.url(forResource: "Arc45GoalClassifier", withExtension: "mlmodelc") else {
            return nil
        }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        guard let mlModel = try? MLModel(contentsOf: url, configuration: config),
              let visionModel = try? VNCoreMLModel(for: mlModel) else {
            return nil
        }
        let req = VNCoreMLRequest(model: visionModel)
        req.imageCropAndScaleOption = .scaleFill
        return req
    }
}
