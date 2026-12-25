import AVFoundation
import CoreVideo
import Foundation
import ImageIO
import QuartzCore

/// 녹화 영상을 1배속으로 재생하면서 현재 화면 프레임(`AVPlayerItemVideoOutput`)을
/// 실시간 카메라와 동일한 `LiveShotAnalyzer`에 흘려보내는 스트리밍 엔진.
///
/// - 추론 중 들어오는 중복 틱은 드롭(`isProcessingFrame`)해 영상 재생이 버벅이지 않도록 유지한다.
final class VideoRealtimeStreamEngine: @unchecked Sendable {
    var onRim: (@Sendable (RimCalibration) -> Void)? {
        didSet { analyzer.onRim = onRim }
    }
    var onBall: (@Sendable ([NormalizedPoint]) -> Void)? {
        didSet { analyzer.onBall = onBall }
    }
    var onShot: (@Sendable (ShotAnalysisReport) -> Void)? {
        didSet { analyzer.onShot = onShot }
    }
    var onTelemetry: (@Sendable (DetectorTelemetry) -> Void)? {
        didSet { analyzer.onTelemetry = onTelemetry }
    }
    var onPlaybackEnded: (@Sendable () -> Void)?

    private let analyzer = LiveShotAnalyzer(minimumShotIntervalOverride: 2.6)
    private let queue = DispatchQueue(label: "arc45.video.stream.queue", qos: .userInitiated)
    private let stateLock = NSLock()

    private var videoOutput: AVPlayerItemVideoOutput?
    private var orientation: CGImagePropertyOrientation = .up
    private var timer: DispatchSourceTimer?
    private var endObserver: NSObjectProtocol?
    private var isProcessingFrame = false

    var hasModel: Bool { analyzer.hasModel }
    var activeVariant: Arc45ModelVariant { analyzer.activeVariant }

    deinit {
        stopStreaming()
        removeEndObserver()
    }

    func attach(to item: AVPlayerItem, orientation: CGImagePropertyOrientation) {
        stopStreaming()
        removeEndObserver()

        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: attributes)
        item.add(output)

        stateLock.lock()
        self.videoOutput = output
        self.orientation = orientation
        self.isProcessingFrame = false
        stateLock.unlock()

        analyzer.resetSession(keepManualRim: false)

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            self?.stopStreaming()
            self?.flushPending()
            self?.onPlaybackEnded?()
        }
    }

    func flushPending() {
        queue.async { [self] in
            analyzer.flushPendingShot()
        }
    }

    func startStreaming() {
        stopStreaming()

        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(2))
        source.setEventHandler { [weak self] in
            self?.pollFrame()
        }

        stateLock.lock()
        timer = source
        stateLock.unlock()

        source.resume()
    }

    func stopStreaming() {
        stateLock.lock()
        let activeTimer = timer
        timer = nil
        stateLock.unlock()
        activeTimer?.cancel()
    }

    func resetForReplay(keepManualRim: Bool) {
        queue.async { [self] in
            analyzer.resetSession(keepManualRim: keepManualRim)
        }
    }

    func setManualRim(_ rim: RimCalibration?) {
        analyzer.setManualRim(rim)
    }

    @discardableResult
    func selectModelVariant(_ variant: Arc45ModelVariant) -> Bool {
        analyzer.selectModelVariant(variant)
    }

    private func pollFrame() {
        stateLock.lock()
        if isProcessingFrame {
            stateLock.unlock()
            return
        }
        guard let output = videoOutput else {
            stateLock.unlock()
            return
        }
        let currentOrientation = orientation
        isProcessingFrame = true
        stateLock.unlock()

        defer {
            stateLock.lock()
            isProcessingFrame = false
            stateLock.unlock()
        }

        let itemTime = output.itemTime(forHostTime: CACurrentMediaTime())
        guard itemTime.isNumeric,
              output.hasNewPixelBuffer(forItemTime: itemTime),
              let pixelBuffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) else {
            return
        }

        analyzer.process(
            pixelBuffer: pixelBuffer,
            time: itemTime.seconds,
            orientation: currentOrientation
        )
    }

    private func removeEndObserver() {
        if let observer = endObserver {
            NotificationCenter.default.removeObserver(observer)
            endObserver = nil
        }
    }
}
