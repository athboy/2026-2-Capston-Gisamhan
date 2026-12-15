import CoreML
import CoreMedia
import Foundation
import Vision

/// iPhone 실기기 60fps 실측 및 정확도 선택용 YOLO11n Core ML 모델 변형.
enum Arc45ModelVariant: String, CaseIterable, Sendable {
    case fast640 = "Arc45Detector640"
    case accurate960 = "Arc45Detector960"

    var shortLabel: String {
        switch self {
        case .fast640: "640px"
        case .accurate960: "960px"
        }
    }

    var toggled: Arc45ModelVariant {
        self == .fast640 ? .accurate960 : .fast640
    }
}

/// 단일 프레임 객체 탐지 결과 + Neural Engine 추론 소요 시간.
struct FrameDetections: Sendable {
    let balls: [BallDetection]
    let bestRim: RimCalibration?
    let inferenceMs: Double
    let variant: Arc45ModelVariant
}

/// HUD에 표시할 실시간 AI 추론 성능 및 물리 검증 텔레메트리.
struct DetectorTelemetry: Equatable, Sendable {
    var variant: Arc45ModelVariant
    var inferenceMs: Double
    var effectiveFPS: Double
    var modelLoaded: Bool
    var lastGravityErrorPercent: Double?
    var lastGravityValid: Bool?
}

/// YOLO11n Core ML(`.mlpackage` → `.mlmodelc`) 기반 공(`ball`) · 림(`rim`) 동시 탐지기.
///
/// - 좌표계: Vision `VNRecognizedObjectObservation.boundingBox` (0~1 정규화, 좌하단 원점, y 위로 증가).
/// - 전처리: `.scaleFit`으로 16:9 프레임을 레터박싱해 학습 시 종횡비를 유지하며,
///   Vision이 자동으로 원본 이미지 정규화 좌표로 역매핑한다.
final class Arc45ObjectDetector: @unchecked Sendable {
    private let lock = NSLock()
    private var activeVariant: Arc45ModelVariant
    private var requests: [Arc45ModelVariant: VNCoreMLRequest] = [:]

    /// 공 탐지 최소 신뢰도 (YOLO11n test Precision 0.92 기준 0.30~0.35가 원거리 공 포착에 유리)
    private let minBallConfidence: Float = 0.30
    /// 림 탐지 최소 신뢰도
    private let minRimConfidence: Float = 0.45

    var variant: Arc45ModelVariant {
        lock.lock(); defer { lock.unlock() }
        return activeVariant
    }

    var isLoaded: Bool {
        lock.lock(); defer { lock.unlock() }
        return requests[activeVariant] != nil
    }

    init(initialVariant: Arc45ModelVariant = .fast640) {
        self.activeVariant = initialVariant
        if let req = Self.loadRequest(for: initialVariant) {
            requests[initialVariant] = req
        } else if let fallback = Self.loadRequest(for: initialVariant.toggled) {
            // 요청한 변형이 번들에 없으면 다른 변형으로 자동 폴백
            self.activeVariant = initialVariant.toggled
            requests[initialVariant.toggled] = fallback
        }
    }

    /// 640px ↔ 960px 모델을 실시간 전환한다 (최초 전환 시 지연 로드 후 캐시).
    @discardableResult
    func selectVariant(_ newVariant: Arc45ModelVariant) -> Bool {
        lock.lock()
        let cached = requests[newVariant]
        lock.unlock()

        if cached != nil {
            lock.lock()
            activeVariant = newVariant
            lock.unlock()
            return true
        }

        guard let loaded = Self.loadRequest(for: newVariant) else { return false }
        lock.lock()
        requests[newVariant] = loaded
        activeVariant = newVariant
        lock.unlock()
        return true
    }

    /// 단일 카메라 프레임에서 공과 림을 동시 탐지하고 추론 시간(ms)을 측정한다.
    func detect(in sampleBuffer: CMSampleBuffer) -> FrameDetections? {
        lock.lock()
        let currentVariant = activeVariant
        let request = requests[currentVariant]
        lock.unlock()

        guard let request else { return nil }

        let start = CFAbsoluteTimeGetCurrent()
        let handler = VNImageRequestHandler(cmSampleBuffer: sampleBuffer, orientation: .up)
        guard (try? handler.perform([request])) != nil else { return nil }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0

        let observations = (request.results as? [VNRecognizedObjectObservation]) ?? []
        var balls: [BallDetection] = []
        var bestRimObs: VNRecognizedObjectObservation?

        for obs in observations {
            guard let rawLabel = obs.labels.first?.identifier else { continue }
            let label = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

            if label == "ball" {
                guard obs.confidence >= minBallConfidence else { continue }
                let box = obs.boundingBox
                balls.append(
                    BallDetection(
                        center: NormalizedPoint(x: box.midX, y: box.midY),
                        widthFraction: box.width,
                        heightFraction: box.height,
                        confidence: obs.confidence
                    )
                )
            } else if label == "rim" || label == "basketball rim" {
                guard obs.confidence >= minRimConfidence else { continue }
                if bestRimObs == nil || obs.confidence > bestRimObs!.confidence {
                    bestRimObs = obs
                }
            }
        }

        let bestRim: RimCalibration? = bestRimObs.map { obs in
            let box = obs.boundingBox
            return RimCalibration(
                center: NormalizedPoint(x: box.midX, y: box.midY),
                widthFraction: box.width
            )
        }

        return FrameDetections(
            balls: balls,
            bestRim: bestRim,
            inferenceMs: elapsedMs,
            variant: currentVariant
        )
    }

    private static func loadRequest(for variant: Arc45ModelVariant) -> VNCoreMLRequest? {
        guard let url = Bundle.main.url(forResource: variant.rawValue, withExtension: "mlmodelc") else {
            return nil
        }
        let config = MLModelConfiguration()
        config.computeUnits = .all // Apple Neural Engine + GPU + CPU 자동 최적 분배
        guard let mlModel = try? MLModel(contentsOf: url, configuration: config),
              let visionModel = try? VNCoreMLModel(for: mlModel) else {
            return nil
        }
        let request = VNCoreMLRequest(model: visionModel)
        request.imageCropAndScaleOption = .scaleFit
        return request
    }
}
